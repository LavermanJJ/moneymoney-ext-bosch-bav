--
-- MoneyMoney Extension for Bosch Vorsorgeplan (bAV) <https://www.boschvorsorgeplan.de/>
--
-- Inofficial extension. Not affiliated with or endorsed by Robert Bosch GmbH
-- or the Bosch Vorsorgeplan portal operator.
--
-- Logs into the participant portal with username/password (plus an optional
-- app-based "Bestätigungscode" second factor) and reads the current total
-- value ("Kontostand") of your Bosch Vorsorgeplan / Bosch Pensionsfonds
-- account from the "Beitragsübersicht" page.
--
-- Licensed under the Apache License, Version 2.0 (the "License");
-- you may not use this file except in compliance with the License.
-- You may obtain a copy of the License at
--
--     http://www.apache.org/licenses/LICENSE-2.0
--
-- Unless required by applicable law or agreed to in writing, software
-- distributed under the License is distributed on an "AS IS" BASIS,
-- WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
-- See the License for the specific language governing permissions and
-- limitations under the License.
--
-- Structure inspired by the Trading 212 MoneyMoney extension by Teal Bauer.
--

WebBanking{
  version     = 1.01,
  url         = "https://www.boschvorsorgeplan.de/",
  services    = { "Bosch Vorsorgeplan" },
  description = "Bosch Vorsorgeplan (bAV)"
}

local connection = Connection()
connection.language = "de-DE"

-- The portal is served under several Bosch domains (all on the same gateway
-- and covered by the same Robert Bosch GmbH EV certificate). It moved its
-- canonical host from www.boschvorsorgeplan.de to www.bosch-bav.de, so the
-- login form may post to either. Only these hosts are ever contacted.
local allowedHosts = {
  ["www.boschvorsorgeplan.de"] = true,
  ["www.bosch-bav.de"]         = true
}
local allowedHostsText = "https://www.boschvorsorgeplan.de oder https://www.bosch-bav.de"

-- Host the session currently lives on. Starts at the original host and
-- follows the portal to whichever allowed host its login form targets, so the
-- session cookies set there are sent with every later request.
local portalHost = "www.boschvorsorgeplan.de"

local function PortalUrl(path)
  return "https://" .. portalHost .. path
end

local loginPath    = "/portal/web/bosch/home"
local overviewPath = "/portal/group/bosch/beitragsubersicht"
local profilePath  = "/portal/group/bosch/account"
local postfachPath = "/portal/group/bosch/postfach"
local logoutPath   = "/portal/c/portal/logout"

-- Carries the second-factor form target from InitializeSession2 step 1 to
-- step 2 (both calls happen within the same extension run/session).
local mfaAction, mfaAuthToken

-- Helpers

local function trim(s)
  return (s:gsub("^%s+", ""):gsub("%s+$", ""))
end

-- Parses amounts as rendered by the portal, e.g. " 12 345,67" (space as
-- thousands separator, comma as decimal separator), into a Lua number.
local function ParseAmount(text)
  if not text then
    return nil
  end
  local cleaned = trim(text):gsub("%s", ""):gsub(",", ".")
  return tonumber(cleaned)
end

-- Reads all <input> fields within a form into a name -> value map.
local function ReadFormFields(form)
  local fields = {}
  form:xpath(".//input"):each(function(_, input)
    local name = input:attr("name")
    if name and name ~= "" then
      fields[name] = input:attr("value") or ""
    end
  end)
  return fields
end

-- RFC 3986 remove_dot_segments, so that "../" in a portal-supplied link cannot
-- end up in a request path verbatim.
local function RemoveDotSegments(path)
  local segments = {}
  for segment in path:gmatch("[^/]+") do
    if segment == ".." then
      table.remove(segments)
    elseif segment ~= "." then
      table.insert(segments, segment)
    end
  end
  local normalized = "/" .. table.concat(segments, "/")
  -- A path ending in "/", "/." or "/.." denotes a directory.
  if normalized ~= "/" and (path:sub(-1) == "/" or path:match("/%.%.?$")) then
    normalized = normalized .. "/"
  end
  return normalized
end

local function NormalizeUrl(url)
  local prefix, path, rest = url:match("^(%a[%w+.%-]*://[^/?#]*)(/[^?#]*)(.*)$")
  if not prefix then
    return url
  end
  return prefix .. RemoveDotSegments(path) .. rest
end

-- Form actions and document links are taken from HTML the portal delivers, so
-- they are never used verbatim: username/password, the second-factor code and
-- the session cookies must only ever be sent to the portal itself. Every such
-- URL is resolved against the page it was found on and then checked to be
-- HTTPS on exactly one of `allowedHosts` - anything else aborts the request.
local function ResolveUrl(url, pageUrl)
  -- Absolute URL (including non-http schemes, which fail the check below).
  if url:match("^%a[%w+.%-]*:") then
    return url
  end
  -- Protocol-relative "//host/path".
  if url:match("^//") then
    return "https:" .. url
  end
  if url:match("^/") then
    return (pageUrl:match("^%a[%w+.%-]*://[^/?#]*") or PortalUrl("")) .. url
  end
  local basePath = pageUrl:gsub("#.*$", "")
  -- Fragment-only reference: keep the page URL, including its query string.
  if url:match("^#") then
    return basePath .. url
  end
  if url:match("^%?") then
    return (basePath:gsub("%?.*$", "")) .. url
  end
  -- Path-relative: replace the last segment of the base path.
  return (basePath:gsub("%?.*$", ""):gsub("[^/]*$", "")) .. url
end

-- Returns the validated absolute URL and its host, or nil plus an error message. Callers in
-- the login phase hand that message straight back to MoneyMoney (which shows
-- it in a dialog); elsewhere it is passed to error().
local function SecureUrl(url, pageUrl, description)
  if type(url) ~= "string" then
    return nil, "Auf der Bosch-Vorsorgeplan-Seite wurde kein Ziel für " .. description ..
      " gefunden. Die Seite wurde vermutlich geändert."
  end

  -- An empty action means "submit to the current document" (HTML spec), so it
  -- resolves to the page the form was found on - which is host-checked below
  -- just like any other target.
  local target = trim(url)
  if target == "" then
    target = pageUrl
  end

  local absolute = NormalizeUrl(ResolveUrl(target, pageUrl))
  local scheme, authority = absolute:match("^(%a[%w+.%-]*)://([^/?#]*)")

  -- Reject anything but https, embedded credentials ("https://host@evil.tld")
  -- and any host other than the portal - including look-alikes such as
  -- "www.boschvorsorgeplan.de.evil.tld".
  local host = authority and (authority:lower():gsub(":443$", "")) or nil
  if not scheme or scheme:lower() ~= "https" or authority:find("@", 1, true) or not allowedHosts[host] then
    return nil, "Unerwartetes Ziel für " .. description .. ": " .. absolute ..
      ". Erlaubt ist ausschließlich " .. allowedHostsText ..
      ". Die Anfrage wurde aus Sicherheitsgründen abgebrochen."
  end

  return absolute, host
end

-- Relative URLs in a response must be resolved against the document's final
-- URL, which after a POST-redirect-GET is not the URL we requested.
-- connection:getBaseURL() reports it; older MoneyMoney versions without that
-- method fall back to the requested URL.
local function ResponseBaseUrl(requestedUrl)
  local ok, documentUrl = pcall(function() return connection:getBaseURL() end)
  if ok and type(documentUrl) == "string" and trim(documentUrl) ~= "" then
    return trim(documentUrl)
  end
  return requestedUrl
end

local function UrlEncodeFields(fields)
  local parts = {}
  for name, value in pairs(fields) do
    table.insert(parts, MM.urlencode(name) .. "=" .. MM.urlencode(value))
  end
  return table.concat(parts, "&")
end

local function LoginFormPresent(html)
  return html:xpath("//form[contains(@class,'sign-in-form')]"):length() > 0
end

local function MfaFormPresent(html)
  return html:xpath("//input[@id='otp']"):length() > 0
end

-- Reads one row's amount from the "Kapitalzusammensetzung" breakdown on the
-- Beitragsübersicht page (e.g. "Mitarbeiterbeitrag" -> your own contribution
-- total). Used as the cost basis of the portfolio position.
local function FindCapitalCategoryAmount(html, label)
  local nodes = html:xpath(
    "//table[@aria-label='Beiträge der Kapitalzusammensetzung']//tr[td[1][normalize-space()='" .. label .. "']]/td[2]"
  )
  if nodes:length() == 0 then
    return nil
  end
  return ParseAmount(nodes:text())
end

-- "Bosch-Personalnummer" from the "Mein Profil" page:
--   <div class="row my-3">
--     <div class="col-12 col-sm-5"> Bosch-Personalnummer </div>
--     <div class="col-12 col-sm-7"> 12345678</div>
--   </div>
local function FindPersonalnummer(html)
  local nodes = html:xpath(
    "//div[contains(concat(' ',normalize-space(@class),' '),' row ')]" ..
    "[./div[normalize-space(text())='Bosch-Personalnummer']]/div[contains(@class,'col-sm-7')]"
  )
  if nodes:length() == 0 then
    return nil
  end
  return trim(nodes:text())
end

-- Links from the "Kontoauszüge und Renteninformationen" category on the
-- Postfach page, e.g.:
--   <h2 id="..._acc_cat_0_hdln">Kontoauszüge und Renteninformationen</h2>
--   <div id="..._acc_cat_0_cnt"> ... <a href=".../postfach?...&fileName=KTO_..._251231.pdf">
--     Kontoauszug 2026 für 2025 (Konto: 1)
--   </a> ... </div>
-- Other categories (Bestätigungsschreiben, Lohnsteuerbescheinigung, ...)
-- are intentionally not touched.
local function FindStatementLinks(html, pageUrl)
  local links = {}
  html:xpath(
    "//h2[contains(@id,'_acc_cat_') and contains(.,'Kontoauszüge und Renteninformationen')]"
  ):each(function(_, headline)
    local contentId = headline:attr("id"):gsub("_hdln$", "_cnt")
    html:xpath("//div[@id='" .. contentId .. "']//a[contains(@href,'fileName=')]"):each(function(_, a)
      local fileName = a:attr("href"):match("fileName=([^&]+)")
      if fileName then
        -- A link pointing somewhere else is skipped rather than fetched. It
        -- must not abort the run, or one odd entry would hide every other
        -- statement in the Postfach.
        local url, urlError = SecureUrl(a:attr("href"), pageUrl, "den Dokument-Download")
        if url then
          table.insert(links, {
            url = url,
            name = trim(a:text()),
            fileName = fileName
          })
        else
          MM.printStatus(urlError)
        end
      end
    end)
  end)
  return links
end

-- Statement filenames end in a YYMMDD date, e.g. "KTO_10000000_001_251231.pdf"
-- -> 2025-12-31.
local function ParseStatementDate(fileName)
  local yy, mm, dd = fileName:match("(%d%d)(%d%d)(%d%d)%.pdf$")
  if not yy then
    return os.time()
  end
  return os.time({ year = 2000 + tonumber(yy), month = tonumber(mm), day = tonumber(dd), hour = 12 })
end

-- WebBanking API impl

function SupportsBank(protocol, bankCode)
  return protocol == ProtocolWebBanking and bankCode == "Bosch Vorsorgeplan"
end

-- Two-step login: step 1 submits username/password, and either finishes
-- (no second factor configured) or returns a challenge for the app-based
-- confirmation code. Step 2 submits that code.
function InitializeSession2(protocol, bankCode, step, credentials, interactive)
  if step == 1 then
    local username, password = credentials[1], credentials[2]

    MM.printStatus("Öffne Login-Seite")
    local loginPageUrl = PortalUrl(loginPath)
    local content, charset = connection:get(loginPageUrl)
    local html = HTML(content, charset)

    local form = html:xpath("//form[contains(@class,'sign-in-form')]")
    if form:length() == 0 then
      return "Das Login-Formular wurde auf der Bosch-Vorsorgeplan-Seite nicht gefunden. Die Seite wurde vermutlich geändert."
    end

    local action, actionHost = SecureUrl(form:attr("action"), ResponseBaseUrl(loginPageUrl), "die Anmeldung")
    if not action then
      return actionHost
    end
    -- Continue on the host the login is submitted to: that is where the
    -- session cookie ends up.
    portalHost = actionHost

    local fields = ReadFormFields(form)

    -- The visible username/password inputs are matched by type, since
    -- their name attributes are Liferay-portlet-instance-specific and can
    -- change (e.g. "_58_login") between deployments.
    form:xpath(".//input[@type='text']"):each(function(_, input)
      fields[input:attr("name")] = username
    end)
    form:xpath(".//input[@type='password']"):each(function(_, input)
      fields[input:attr("name")] = password
    end)

    MM.printStatus("Melde an")
    local respContent, respCharset = connection:post(action, UrlEncodeFields(fields), "application/x-www-form-urlencoded")
    local respHtml = HTML(respContent, respCharset)

    if MfaFormPresent(respHtml) then
      local mfaForm = respHtml:xpath("//form[.//input[@id='otp']]")
      -- The login POST is answered with a redirect, so the MFA form's action is
      -- relative to the redirect target, not to `action`.
      local mfaTarget, mfaUrlError =
        SecureUrl(mfaForm:attr("action"), ResponseBaseUrl(action), "die Zwei-Faktor-Authentifizierung")
      if not mfaTarget then
        return mfaUrlError
      end

      mfaAction = mfaTarget
      mfaAuthToken = mfaForm:xpath(".//input[@name='p_auth']"):attr("value")

      local label = trim(respHtml:xpath("//label[@for='otp']"):text() or "Bestätigungscode")
      label = label:gsub("%s*%*%s*$", "")

      return {
        title = "Bosch Vorsorgeplan – Zwei-Faktor-Authentifizierung",
        challenge = "Bitte geben Sie den Code aus Ihrer Authenticator-App ein.",
        label = label
      }
    end

    if LoginFormPresent(respHtml) then
      return LoginFailed
    end

    -- No second factor configured for this account - already done.
    return nil
  elseif step == 2 then
    local otp = credentials[1]

    if not mfaAction or not mfaAuthToken then
      return "Interner Fehler: Die Sitzung für die Zwei-Faktor-Authentifizierung ist ungültig. Bitte erneut versuchen."
    end

    local postContent = UrlEncodeFields({
      p_auth = mfaAuthToken,
      action = "next",
      otp = otp
    })

    MM.printStatus("Prüfe Bestätigungscode")
    local mfaUrl, urlError = SecureUrl(mfaAction, PortalUrl(loginPath), "die Zwei-Faktor-Authentifizierung")
    if not mfaUrl then
      mfaAction, mfaAuthToken = nil, nil
      return urlError
    end

    local respContent, respCharset = connection:post(mfaUrl, postContent, "application/x-www-form-urlencoded")
    local respHtml = HTML(respContent, respCharset)

    mfaAction, mfaAuthToken = nil, nil

    if MfaFormPresent(respHtml) then
      return LoginFailed
    end

    return nil
  end

  return "Unbekannter Login-Schritt: " .. tostring(step)
end

function ListAccounts(knownAccounts)
  MM.printStatus("Rufe Bosch-Personalnummer ab")
  local content, charset = connection:get(PortalUrl(profilePath))
  local html = HTML(content, charset)

  local accountNumber = FindPersonalnummer(html) or "Bosch-Vorsorgeplan"

  return {
    {
      name = "Bosch Vorsorgeplan",
      accountNumber = accountNumber,
      currency = "EUR",
      portfolio = true,
      type = AccountTypePortfolio
    }
  }
end

function RefreshAccount(account, since)
  MM.printStatus("Rufe Kontostand ab")
  local overviewPageUrl = PortalUrl(overviewPath)
  local content, charset = connection:get(overviewPageUrl)
  local html = HTML(content, charset)

  -- Total "Kontostand" on the Beitragsübersicht page:
  --   <div class="col-lg-8 amount-display"> <h2>Kontostand</h2> ...
  --     <div class="col-12 text-right"><div class="h2 highlight"> 12 345,67</div></div>
  local amountNodes = html:xpath("//div[contains(@class,'amount-display')]//div[contains(concat(' ', normalize-space(@class), ' '), ' h2 ') and contains(@class,'highlight')]")
  if amountNodes:length() == 0 then
    error("Der Kontostand konnte nicht aus der Beitragsübersicht-Seite ausgelesen werden (" .. overviewPageUrl .. "). Möglicherweise wurde die Seite geändert oder die Sitzung ist abgelaufen.")
  end

  local balance = ParseAmount(amountNodes:text())
  if not balance then
    error("Der Kontostand-Text (" .. tostring(amountNodes:text()) .. ") konnte nicht als Zahl interpretiert werden.")
  end

  -- Model the whole bAV as a single portfolio position so MoneyMoney's Depot
  -- shows the gain you actually care about:
  --   cost basis (Einstand) = your own Mitarbeiterbeitrag (Entgeltumwandlung)
  --   current value         = Kontostand
  -- The Gewinn MoneyMoney then computes = Kontostand - Mitarbeiterbeitrag =
  -- the Arbeitgeber-Beiträge (Firmenbeitrag, Firmenzuschuss, AVWL) plus the
  -- Wertzuwachs, i.e. everything you did not pay yourself. If the
  -- Mitarbeiterbeitrag can't be read, cost falls back to 0 (Gewinn = full value).
  local eigenbeitrag = FindCapitalCategoryAmount(html, "Mitarbeiterbeitrag") or 0

  local security = {
    name = "Bosch Vorsorgeplan (Gewinn = Arbeitgeber-Beiträge + Wertzuwachs)",
    quantity = 1,
    amount = balance,
    price = balance,
    currencyOfPrice = "EUR",
    purchasePrice = eigenbeitrag,
    currencyOfPurchasePrice = "EUR"
  }

  return { securities = { security } }
end

-- Undocumented MoneyMoney entry point (not in the public WebBanking API
-- reference, but supported by the app - it feeds the "Dokumente" view).
-- Downloads Kontoauszug/Renteninformation PDFs from the Postfach that
-- MoneyMoney doesn't already have, identified by their filename.
function FetchStatements(accounts, knownIdentifiers)
  MM.printStatus("Suche Kontoauszüge im Postfach")
  local postfachPageUrl = PortalUrl(postfachPath)
  local content, charset = connection:get(postfachPageUrl)
  local html = HTML(content, charset)

  -- knownIdentifiers is a map identifier -> true, so it can be queried directly.
  local statements = {}
  for _, link in ipairs(FindStatementLinks(html, ResponseBaseUrl(postfachPageUrl))) do
    if not knownIdentifiers[link.fileName] then
      MM.printStatus("Lade " .. link.name)
      local pdfContent = connection:get(link.url)
      table.insert(statements, {
        pdf = pdfContent,
        filename = link.fileName,
        identifier = link.fileName,
        name = link.name,
        creationDate = ParseStatementDate(link.fileName)
      })
    end
  end

  return { statements = statements }
end

function EndSession()
  connection:get(PortalUrl(logoutPath))
end
