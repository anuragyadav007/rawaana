const find = selector => document.querySelector(selector);
const origin = find('meta[name="rawaana-api-origin"]').content || location.origin;
const roleNames = { super_admin: "Super admin", admin: "Admin", staff: "Staff" };
const views = { overview: "Overview", network: "Network", analytics: "Analytics", access: "Staff access", profile: "My profile" };
const editorNames = { countries: "country", states: "state", cities: "city", hubs: "hub", coverage: "delivery PIN", routes: "shipping route", accounts: "staff account" };
const editor = find("#editor");
const login = find("#login");
const managerForm = find("#hub-manager-form");
const managerCreate = find("#hub-manager-create");
const openManagerCreate = find("#open-hub-manager-create");
const managerProfile = find("#hub-manager-profile");
const managerStatusNames = { active: "Active", deactivated: "Deactivated", terminated: "Terminated" };
let managerCatalog;
let selectedManagerId;
const networkSections = [...document.querySelectorAll("[data-network-section]")];
let networkSection = networkSections[0];
let session;
let records = [];
let availableCities = [];
let availableCountries = [];
let availableStates = [];

async function api(path, method = "GET", data) {
  const headers = { Accept: "application/json" };
  if (session) headers.Authorization = "Bearer " + session.token;
  if (data) headers["Content-Type"] = "application/json";
  let response;
  try {
    response = await fetch(new URL("/api/v1/" + path, origin), {
      method, headers, cache: "no-store", body: data ? JSON.stringify(data) : undefined, signal: AbortSignal.timeout(8000)
    });
  } catch {
    throw new Error("The API gateway could not be reached. Check the connection, then select Refresh.");
  }
  if (!response.ok) {
    if (response.status === 401 && session) signOut();
    const { error } = await response.json().catch(() => ({}));
    const details = {
      invalid_route_details: "Choose different dispatch and delivery cities and select at least one service.",
      route_city_unavailable: "One of the selected cities is no longer available or its location changed. Refresh Network and choose again.",
      invalid_profile: "Check your name, email, and phone format.",
      incorrect_password: "The current password is incorrect.",
      invalid_new_password: "Use a different password with 12 to 128 characters.",
      invalid_hub_password: "Use a hub manager password with 8 to 128 characters.",
      invalid_hub_manager: "Check the manager’s name, username, email, phone and temporary password.",
      invalid_hub_assignment: "The selected hub is no longer available in that location. Refresh Staff access and choose again.",
      username_exists: "That hub manager username is already in use.",
      account_changed: "This account changed in another session. Reopen its profile and try again.",
      kyc_unavailable: "KYC storage is unavailable.",
      invalid_kyc_review: "Choose a decision and provide a note if you’re requesting changes.",
      kyc_changed: "The KYC submission changed. Reopen KYC verification and try again.",
      profile_changed: "Your account changed in another session. Reopen My profile and try again."
    };
    if (details[error]) throw new Error(details[error]);
    const messages = {
      400: "Check the values and choose an existing city.",
      401: "Check your credentials or sign in again.",
      403: "Your role cannot make this change.",
      409: "An account with this email already exists.",
      429: "Too many attempts. Please wait and try again.",
      502: "The gateway cannot reach a service. Select Refresh to retry.",
      503: "A backend service is temporarily unavailable. Select Refresh to retry."
    };
    throw new Error(messages[response.status] ?? "The service is unavailable. Try again.");
  }
  return response.json();
}

function signOut() {
  session = undefined;
  records = [];
  availableCities = [];
  availableCountries = [];
  availableStates = [];
  editor.close();
  managerProfile.close();
  selectedManagerId = undefined;
  managerCatalog = undefined;
  find("#dashboard").hidden = true;
  find("#login-panel").hidden = false;
  for (const form of document.querySelectorAll("form")) {
    form.reset();
    form.querySelector('[role="status"]').textContent = "";
  }
  find("#directory-filter").value = "";
  selectNetworkSection(networkSections[0]);
  find("#directory-empty").hidden = true;
  find("#account-list").replaceChildren();
  for (const selector of ["#hub-manager-list", "#hub-manager-details", "#hub-manager-activity"]) find(selector).replaceChildren();
  find("#hub-manager-name").textContent = "Hub manager profile";
  resetManagerKyc();
  managerCreate.close();
  openManagerCreate.disabled = true;
  find("#hub-manager-create-status").textContent = "";
  login.elements.email.focus();
}

const number = new Intl.NumberFormat();
const dayLabel = new Intl.DateTimeFormat(undefined, { month: "short", day: "numeric", timeZone: "UTC" });
const dateLabel = new Intl.DateTimeFormat(undefined, { dateStyle: "medium", timeStyle: "short" });
const canPublish = () => ["super_admin", "admin"].includes(session?.account.role);

function populateOverview({ counts, days, activity }) {
  const empty = find("#network-empty-notice");
  empty.hidden = counts.cities > 0 || counts.hubs > 0;
  empty.textContent = canPublish() ? "No cities or hubs have been published yet. Open Network to add your first city." : "No cities or hubs have been published yet.";
  for (const metric of document.querySelectorAll("[data-metric]")) {
    metric.textContent = number.format(counts[metric.dataset.metric]);
  }
  const recent = find("#activity");
  recent.replaceChildren();
  if (!activity.length) {
    const item = document.createElement("li");
    item.textContent = "No publishing activity recorded yet.";
    recent.append(item);
  }
  for (const record of activity) {
    const item = document.createElement("li");
    const title = document.createElement("span");
    title.textContent = (editorNames[record.resource] ?? "Network record") + " · " + record.resourceKey;
    const time = document.createElement("time");
    time.dateTime = record.changedAt;
    time.textContent = dateLabel.format(new Date(record.changedAt));
    item.append(title, time);
    recent.append(item);
  }

  const chart = find("#chart");
  chart.replaceChildren();
  const dailyCounts = new Map(days.map(day => [day.day, day.changes]));
  const maximum = Math.max(1, ...dailyCounts.values());
  const today = new Date();
  for (let offset = 6; offset >= 0; offset--) {
    const date = new Date(today.getTime() - offset * 86400000);
    const count = dailyCounts.get(date.toISOString().slice(0, 10)) ?? 0;
    const item = document.createElement("li");
    const day = document.createElement("span");
    day.textContent = dayLabel.format(date);
    const bar = document.createElement("progress");
    bar.max = maximum;
    bar.value = count;
    bar.setAttribute("aria-label", day.textContent + ": " + count + " published changes");
    const value = document.createElement("strong");
    value.textContent = number.format(count);
    item.append(day, bar, value);
    chart.append(item);
  }
}

function cell(row, text) {
  const td = document.createElement("td");
  td.textContent = text;
  row.append(td);
  return td;
}

function selectNetworkSection(button) {
  networkSection = button;
  for (const section of networkSections) section.setAttribute("aria-pressed", String(section === button));
  find("#network-section-title").textContent = button.textContent;
  find("#publish").textContent = button.dataset.addLabel;
  renderDirectory();
}

function renderDirectory() {
  const query = find("#directory-filter").value.trim().toLowerCase();
  const type = networkSection.dataset.networkSection;
  const showService = type === "routes";
  find("#directory-record-column").textContent = showService ? "Route" : "Record";
  find("#route-service-column").hidden = !showService;
  find("#directory-location-column").hidden = showService;
  const table = find("#catalog");
  for (const body of [...table.tBodies]) body.remove();
  const groups = new Map();
  for (const record of records) {
    if (record.type !== type) continue;
    const recordId = record.id ?? record.pin ?? (record.originCityId && record.cityId ? record.originCityId + " → " + record.cityId : "");
    const name = showService
      ? record.originCity ? record.originCity + " → " + record.city : record.origin + " → " + (record.destination || record.city)
      : record.name ?? record.pin ?? record.city ?? record.region;
    const location = [record.city, record.region, record.country, record.callingCode].filter(Boolean).join(", ");
    if (![name, recordId, location, record.service, record.origin, record.destination, record.postalCode].join(" ").toLowerCase().includes(query)) continue;
    const key = showService && JSON.stringify(record.originCity
      ? ["city", record.originCityId, record.cityId]
      : ["pin", record.origin, record.destination, record.cityId]);
    let group = groups.get(key);
    const row = document.createElement("tr");
    if (!group) {
      group = { body: table.createTBody() };
      groups.set(key, group);
    }
    if (showService) {
      if (group.heading) {
        group.heading.rowSpan += 1;
      } else {
        const heading = document.createElement("th");
        heading.scope = "rowgroup";
        heading.className = "route-heading";
        heading.textContent = name;
        const destination = document.createElement("small");
        destination.textContent = location;
        heading.append(destination);
        row.append(heading);
        group.heading = heading;
      }
      cell(row, record.service ?? "");
    } else {
      const label = cell(row, name);
      if (recordId) {
        const id = document.createElement("small");
        id.textContent = recordId;
        label.append(id);
      }
      cell(row, location);
    }
    cell(row, record.lifecycle === "inactive" ? "Inactive" : record.type === "hubs" ? record.status === "open" ? "Open" : "Planned" : record.enabled === 0 ? "Paused" : record.outerArea ? "Outer area ? " + formatMoney(record.surchargeMinor, record.surchargeCurrency) : "Published");
    const action = cell(row, canPublish() ? "" : "View only");
    const controls = document.createElement("div");
    controls.className = "record-actions";
    action.append(controls);
    const actionTarget = showService ? name + " · " + record.service : name;
    if (canPublish() && record.type !== "states" && (record.type !== "routes" || record.originCity)) {
      const edit = document.createElement("button");
      edit.type = "button";
      edit.className = "secondary";
      edit.textContent = "Edit";
      edit.setAttribute("aria-label", "Edit " + actionTarget);
      edit.disabled = false;
      edit.addEventListener("click", async () => {
        edit.disabled = true;
        try {
          openEditor(record.type, record);
        } catch (error) {
          find("#network-status").textContent = error.message;
        } finally {
          edit.disabled = false;
        }
      });
      controls.append(edit);
    }
    if (session?.account.role === "super_admin") {
      const activate = record.lifecycle === "inactive" || record.enabled === 0;
      const changes = [[activate ? "Activate" : "Deactivate", activate ? "active" : "inactive"], ["Delete", "deleted"]];
      for (const [label, status] of changes) {
        const button = document.createElement("button");
        button.type = "button";
        button.className = status === "deleted" ? "danger" : "secondary";
        button.textContent = label;
        button.setAttribute("aria-label", label + " " + actionTarget);
        button.addEventListener("click", async () => {
          if (status === "deleted" && !window.confirm("Delete " + actionTarget + "? This removes the record from the directory and hides dependent entries. This action cannot be undone here.")) return;
          if (status === "inactive" && ["countries", "states", "cities"].includes(record.type) &&
              !window.confirm("Deactivate " + name + "? Dependent entries will also be hidden from the public website.")) return;
          const feedback = find("#network-status");
          for (const control of controls.querySelectorAll("button")) control.disabled = true;
          try {
            await api("admin/network-status", "PUT", { resource: record.type, key: record.lifecycleId, status });
            await loadDirectory();
            feedback.textContent = status === "deleted" ? "Record deleted." : status === "inactive" ? "Record deactivated." : "Record activated.";
          } catch (error) {
            feedback.textContent = error.message;
          } finally {
            for (const control of controls.querySelectorAll("button")) control.disabled = false;
          }
        });
        controls.append(button);
      }
    }
    group.body.append(row);
  }
  const empty = find("#directory-empty");
  empty.hidden = groups.size > 0;
  empty.textContent = query ? "No records match your search." : "No records in this section yet.";
}

async function loadDirectory() {
  const { cities, hubs, pins, routes, countries, states } = await api("admin/network");
  availableCountries = countries.filter(country => country.lifecycle === "active");
  const countriesByCode = new Set(availableCountries.map(country => country.code));
  availableStates = states.filter(state => state.lifecycle === "active" && countriesByCode.has(state.country));
  const activeRegions = new Set(availableStates.map(state => state.country + ":" + state.region));
  availableCities = cities.filter(city => city.lifecycle === "active" && activeRegions.has(city.country + ":" + city.region));
  records = [...countries.map(country => ({ ...country, country: country.code, id: country.code, type: "countries" })),
    ...states.map(state => ({ ...state, id: state.country + ":" + state.region, type: "states" })), ...cities.map(city => ({ ...city, type: "cities" })), ...hubs.map(hub => ({ ...hub, type: "hubs" })),
    ...pins.map(pin => ({ ...pin, type: "coverage" })), ...routes.map(route => ({ ...route, type: "routes" }))];
  renderDirectory();
}

async function loadAccounts() {
  const { accounts } = await api("admin/accounts");
  const table = find("#account-list");
  table.replaceChildren();
  for (const account of accounts) {
    const row = document.createElement("tr");
    cell(row, account.name);
    cell(row, account.email);
    cell(row, roleNames[account.role]);
    table.append(row);
  }
}

function setManagerOptions({ country, region, cityId, hubId }) {
  const { countries, states, cities, hubs } = managerCatalog;
  function fill(field, entries, value, label, placeholder) {
    const previous = field.value;
    field.replaceChildren(new Option(placeholder, ""));
    for (const entry of entries) field.add(new Option(label(entry), value(entry)));
    if (entries.some(entry => value(entry) === previous)) field.value = previous;
    field.disabled = !entries.length;
  }
  const active = entry => entry.lifecycle === "active";
  fill(country, countries.filter(active), item => item.code, item => item.name, "Choose a country");
  fill(region, states.filter(item => active(item) && item.country === country.value), item => item.region, item => item.region, "Choose a state or region");
  fill(cityId, cities.filter(item => active(item) && item.country === country.value && item.region === region.value),
    item => item.id, item => item.city, "Choose a city");
  fill(hubId, hubs.filter(item => active(item) && item.country === country.value && item.region === region.value && item.cityId === cityId.value),
    item => item.id, item => item.name, "Choose a hub");
  managerForm.querySelector("button").disabled = !hubId.value;
}

async function loadHubManagers() {
  const { accounts } = await api("admin/hub-managers");
  if (!session) return;
  const table = find("#hub-manager-list");
  table.replaceChildren();
  if (!accounts.length) {
    const row = table.insertRow();
    cell(row, "No hub manager accounts yet.").colSpan = 6;
  }
  for (const account of accounts) {
    const row = table.insertRow();
    cell(row, account.name);
    cell(row, account.username);
    cell(row, [account.hubName, account.city, account.region, account.country].join(", "));
    cell(row, managerStatusNames[account.status]);
    cell(row, account.lastLoginAt ? dateLabel.format(account.lastLoginAt) : "Never");
    const button = document.createElement("button");
    button.className = "secondary";
    button.type = "button";
    button.textContent = "View profile";
    button.setAttribute("aria-label", "View profile for " + account.name);
    button.addEventListener("click", () => openHubManager(account.id));
    cell(row, "").append(button);
  }
}

async function openHubManager(id) {
  selectedManagerId = id;
  resetManagerKyc();
  find("#hub-manager-password").reset();
  find('#hub-manager-password [role="status"]').textContent = "";
  find("#hub-manager-status").textContent = "Loading profile…";
  find("#hub-manager-details").replaceChildren();
  find("#hub-manager-activity").replaceChildren();
  find("#hub-manager-name").textContent = "Hub manager profile";
  for (const control of managerProfile.querySelectorAll("[data-manager-status], #hub-manager-password button")) control.disabled = true;
  if (!managerProfile.open) managerProfile.showModal();
  try {
    await renderHubManager(id);
  } catch (error) {
    if (selectedManagerId === id) find("#hub-manager-status").textContent = error.message;
  }
}

async function renderHubManager(id) {
  const { account, activity } = await api("admin/hub-managers/" + id);
  if (!session || selectedManagerId !== id) return;
  find("#hub-manager-name").textContent = account.name;
  const { assignment, analytics } = account;
  const details = find("#hub-manager-details");
  details.replaceChildren();
  for (const [label, value] of [
    ["Username", account.username], ["Work email", account.email], ["Phone", account.phone || "—"], ["Job title", account.jobTitle],
    ["Country", assignment.country], ["State or region", assignment.region], ["City", assignment.city], ["Hub", assignment.hubName],
    ["Status", managerStatusNames[account.status]], ["Password change", account.mustChangePassword ? "Required" : "Up to date"],
    ["Created", dateLabel.format(account.createdAt)], ["Profile updated", dateLabel.format(account.updatedAt)],
    ["Last sign-in", account.lastLoginAt ? dateLabel.format(account.lastLoginAt) : "Never"],
    ["Successful sign-ins", number.format(analytics.signIns)], ["Active sessions", number.format(analytics.activeSessions)]
  ]) {
    const pair = document.createElement("div");
    const term = document.createElement("dt"), definition = document.createElement("dd");
    term.textContent = label;
    definition.textContent = value;
    pair.append(term, definition);
    details.append(pair);
  }
  const events = find("#hub-manager-activity");
  events.replaceChildren();
  const labels = { created: "Account created", signed_in: "Signed in", deactivated: "Account deactivated", terminated: "Account terminated",
    reactivated: "Account activated", password_reset: "Temporary password issued", password_changed: "Password changed",
    kyc_submitted: "KYC submitted", kyc_approved: "KYC approved", kyc_changes_requested: "KYC changes requested",
    kyc_document_accessed: "ID document downloaded", kyc_selfie_accessed: "Face photo downloaded" };
  for (const entry of activity) {
    const item = document.createElement("li");
    item.textContent = (labels[entry.action] ?? entry.action) + " · " + entry.actor + " · " + dateLabel.format(entry.occurredAt);
    events.append(item);
  }
  for (const control of managerProfile.querySelectorAll("[data-manager-status]")) {
    control.hidden = control.dataset.managerStatus === account.status || (account.status === "terminated" && control.dataset.managerStatus === "deactivated");
    control.disabled = false;
  }
  find("#hub-manager-password button").disabled = false;
  find("#hub-manager-status").textContent = "";
}

async function loadStaffAccess() {
  const [catalog] = await Promise.all([api("admin/network"), loadAccounts(), loadHubManagers()]);
  if (!session) return;
  managerCatalog = catalog;
  setManagerOptions(managerForm.elements);
  openManagerCreate.disabled = false;
}

openManagerCreate.disabled = true;
managerForm.querySelector("button").disabled = true;
openManagerCreate.addEventListener("click", () => {
  if (session?.account.role !== "super_admin" || !managerCatalog) return;
  managerForm.reset();
  managerForm.querySelector('[role="status"]').textContent = "";
  setManagerOptions(managerForm.elements);
  managerCreate.showModal();
});
const closeManagerCreate = find("#close-hub-manager-create");
closeManagerCreate.addEventListener("click", () => managerCreate.close());
managerCreate.addEventListener("cancel", event => {
  if (closeManagerCreate.disabled) event.preventDefault();
});
managerCreate.addEventListener("close", () => managerForm.reset());
for (const field of ["country", "region", "cityId", "hubId"]) {
  managerForm.elements[field].addEventListener("change", () => {
    if (managerCatalog) setManagerOptions(managerForm.elements);
  });
}
handle(managerForm, async data => {
  if (!data.hubId) throw new Error("Choose a hub.");
  closeManagerCreate.disabled = true;
  try {
    const { account } = await api("admin/hub-managers", "POST", data);
    const result = find("#hub-manager-create-status");
    result.textContent = "Hub manager " + account.username + " created.";
    closeManagerCreate.disabled = false;
    managerCreate.close();
    openManagerCreate.focus();
    try {
      await loadHubManagers();
    } catch (error) {
      if (session) result.textContent += " The list could not refresh. " + error.message;
    }
  } finally {
    closeManagerCreate.disabled = false;
  }
});
find("#close-hub-manager").addEventListener("click", () => managerProfile.close());
managerProfile.addEventListener("close", () => {
  selectedManagerId = undefined;
  resetManagerKyc();
  find("#hub-manager-password").reset();
});

const kycPanel = find("#hub-manager-kyc-panel");
const kycReview = find("#hub-manager-kyc-review");
const kycStatus = find("#hub-manager-kyc-status");
let kycRevision;

function resetManagerKyc() {
  kycPanel.open = false;
  kycRevision = undefined;
  kycStatus.textContent = "";
  find("#hub-manager-kyc-details").replaceChildren();
  find("#hub-manager-kyc-files").hidden = true;
  kycReview.hidden = true;
  kycReview.reset();
  kycReview.querySelector('[role="status"]').textContent = "";
}

function renderManagerKyc(kyc) {
  kycRevision = kyc.revision;
  const labels = {
    not_submitted: "No KYC submission.",
    pending: "Pending manual review. Compare the ID document and face photo before approving.",
    approved: "Identity approved by a super admin.",
    changes_requested: "Changes requested."
  };
  kycStatus.textContent = labels[kyc.status] + (kyc.reviewNote ? " " + kyc.reviewNote : "");
  find("#hub-manager-kyc-files").hidden = !kyc.revision;
  kycReview.hidden = kyc.status !== "pending";
  const details = find("#hub-manager-kyc-details");
  details.replaceChildren();
  if (!kyc.bank) return;
  for (const [name, value] of [
    ["Document", kyc.documentType], ["Account holder", kyc.bank.holder], ["Bank", kyc.bank.bankName],
    ["Account ending", kyc.bank.lastFour], ["IFSC", kyc.bank.ifsc]
  ]) {
    const pair = document.createElement("div");
    const term = document.createElement("dt"), definition = document.createElement("dd");
    term.textContent = name;
    definition.textContent = value;
    pair.append(term, definition);
    details.append(pair);
  }
}

kycPanel.addEventListener("toggle", async () => {
  const id = selectedManagerId;
  if (!kycPanel.open || !id) return;
  kycStatus.textContent = "Loading KYC status…";
  kycReview.hidden = true;
  find("#hub-manager-kyc-files").hidden = true;
  try {
    const { kyc } = await api("admin/hub-managers/" + id + "/kyc");
    if (selectedManagerId === id && kycPanel.open) renderManagerKyc(kyc);
  } catch (error) {
    if (selectedManagerId === id) kycStatus.textContent = error.message;
  }
});

for (const button of kycPanel.querySelectorAll("[data-kyc-file]")) {
  button.addEventListener("click", async () => {
    const id = selectedManagerId;
    if (!id) return;
    button.disabled = true;
    try {
      const { file } = await api("admin/hub-managers/" + id + "/kyc/" + button.dataset.kycFile);
      if (selectedManagerId !== id || !kycPanel.open) return;
      const bytes = Uint8Array.from(atob(file.base64), char => char.charCodeAt(0));
      const url = URL.createObjectURL(new Blob([bytes], { type: file.contentType }));
      const download = document.createElement("a");
      download.href = url;
      download.download = file.filename;
      download.click();
      setTimeout(() => URL.revokeObjectURL(url), 1000);
    } catch (error) {
      if (selectedManagerId === id) kycStatus.textContent = error.message;
    } finally {
      button.disabled = false;
    }
  });
}

handle(kycReview, async data => {
  const id = selectedManagerId;
  if (!id || !kycRevision) return;
  const { kyc } = await api("admin/hub-managers/" + id + "/kyc/review", "PUT", { ...data, revision: kycRevision });
  if (selectedManagerId !== id) return;
  kycReview.reset();
  renderManagerKyc(kyc);
  await renderHubManager(id);
});

for (const control of managerProfile.querySelectorAll("[data-manager-status]")) {
  control.addEventListener("click", async () => {
    const id = selectedManagerId;
    if (!id) return;
    const status = control.dataset.managerStatus;
    if (status === "terminated" && !window.confirm("Terminate this hub manager’s access and sign them out?")) return;
    const controls = [...managerProfile.querySelectorAll("[data-manager-status], #hub-manager-password button")];
    for (const button of controls) button.disabled = true;
    try {
      await api("admin/hub-managers/" + id + "/status", "PUT", { status });
      await Promise.all([renderHubManager(id), loadHubManagers()]);
      if (selectedManagerId === id) find("#hub-manager-status").textContent = "Account status updated.";
    } catch (error) {
      if (selectedManagerId === id) find("#hub-manager-status").textContent = error.message;
    } finally {
      if (selectedManagerId === id) for (const button of controls) button.disabled = false;
    }
  });
}
handle(find("#hub-manager-password"), async (data, status) => {
  const id = selectedManagerId;
  if (!id) return;
  await api("admin/hub-managers/" + id + "/password", "POST", data);
  if (selectedManagerId !== id) return;
  find("#hub-manager-password").reset();
  await renderHubManager(id);
  status.textContent = "Temporary password set. Existing sessions were signed out.";
});

async function refresh(view) {
  const status = find("#" + view + "-status");
  if (!status) return;
  status.textContent = "Loading…";
  try {
    if (view === "overview" || view === "analytics") populateOverview(await api("admin/overview"));
    if (view === "network") {
      find("#directory-empty").hidden = true;
      await loadDirectory();
    }
    if (view === "access") await loadStaffAccess();
    if (view === "profile") applyAccount(await api("admin/session"));
    status.textContent = "";
  } catch (error) {
    status.textContent = error.message;
  }
}

function showView(view, moveFocus = true) {
  if (!session || !(view in views) || (view === "access" && session.account.role !== "super_admin")) return;
  for (const panel of document.querySelectorAll("[data-panel]")) panel.hidden = panel.dataset.panel !== view;
  for (const button of document.querySelectorAll("[data-view]")) {
    if (button.dataset.view === view) button.setAttribute("aria-current", "page");
    else button.removeAttribute("aria-current");
  }
  find("#view-name").textContent = views[view];
  if (moveFocus) {
    const heading = find('[data-panel="' + view + '"] h1');
    heading.tabIndex = -1;
    heading.focus();
  }
  refresh(view);
}

const countryNames = new Intl.DisplayNames(["en"], { type: "region" });
function formatMoney(minor, currency) {
  const format = new Intl.NumberFormat(undefined, { style: "currency", currency });
  return format.format(minor / (10 ** format.resolvedOptions().maximumFractionDigits));
}
function choices(select, values, placeholder, display = value => value) {
  select.replaceChildren(new Option(placeholder, ""));
  for (const value of values) select.add(new Option(display(value), value));
}
function setLocationFields(form, record, prefix = "") {
  const fields = form.elements;
  const field = name => fields[prefix ? prefix + name[0].toUpperCase() + name.slice(1) : name];
  const country = field("country"), region = field("region"), cityId = field("cityId");
  if (country?.tagName !== "SELECT") return;
  country.disabled = false;
  if (cityId) cityId.disabled = false;
  choices(country, availableCountries.map(item => item.code), "Choose country", code => {
    const item = availableCountries.find(entry => entry.code === code);
    return (item.name === code ? countryNames.of(code) : item.name) + " (" + code + ")";
  });
  const refreshCity = () => {
    if (cityId) {
      const eligible = availableCities.filter(city => city.country === country.value && city.region === region.value);
      choices(cityId, eligible.map(city => city.id), "Choose city", id => eligible.find(city => city.id === id).city);
      cityId.disabled = !region.value;
    }
    const postal = fields.pin ?? fields.postalCode;
    if (postal) {
      postal.inputMode = country.value === "IN" ? "numeric" : "text";
      postal.pattern = country.value === "IN" ? "[1-9][0-9]{5}" : ".*";
    }
    const currency = form.querySelector("[data-currency]");
    if (currency) currency.textContent = availableCountries.find(item => item.code === country.value)?.currency ?? "";
  };
  const refreshRegion = preferred => {
    if (region?.tagName === "SELECT") {
      const states = availableStates.filter(item => item.country === country.value).map(item => item.region);
      choices(region, states, "Choose state or region");
      region.value = preferred ?? (states.length === 1 ? states[0] : "");
      region.disabled = !country.value;
    }
    refreshCity();
  };
  country.value = record?.country ?? (country.options.length === 2 ? country.options[1].value : "");
  country.onchange = () => refreshRegion();
  if (region?.tagName === "SELECT") region.onchange = refreshCity;
  refreshRegion(record?.region);
  if (cityId && record?.cityId) cityId.value = record.cityId;
}

function syncSurcharge(form) {
  const active = form.elements.outerArea.checked;
  form.querySelector("[data-surcharge]").hidden = !active;
  form.elements.surcharge.disabled = !active;
  form.elements.surcharge.required = active;
}

const servicePicker = find("[data-route-service-picker]");
const allServices = servicePicker.querySelector("[data-all-services]");
const serviceOptions = [...servicePicker.querySelectorAll('input[name="services"]')];
let editingRouteService;
const routeForm = servicePicker.closest("form");
function excludeSameCity() {
  const { originCityId, destinationCityId } = routeForm.elements;
  for (const [select, other] of [[originCityId, destinationCityId], [destinationCityId, originCityId]]) {
    for (const option of select.options) option.disabled = Boolean(option.value && option.value === other.value);
  }
}
routeForm.addEventListener("change", excludeSameCity);
function syncAllServices() {
  const checked = serviceOptions.filter(option => option.checked).length;
  allServices.checked = checked === serviceOptions.length;
  allServices.indeterminate = checked > 0 && checked < serviceOptions.length;
}
allServices.addEventListener("change", () => {
  for (const option of serviceOptions) option.checked = allServices.checked;
  syncAllServices();
});
for (const option of serviceOptions) option.addEventListener("change", syncAllServices);

function openEditor(type, record) {
  if (type === "accounts" ? session?.account.role !== "super_admin" : !canPublish()) return;
  const form = type === "accounts" ? find("#accounts") : find('form[data-resource="' + type + '"]');
  for (const other of editor.querySelectorAll("form")) other.hidden = other !== form;
  form.reset();
  const status = form.querySelector('[role="status"]');
  status.textContent = "";
  if (type === "routes") {
    setLocationFields(form, record && { country: record.originCountry, region: record.originRegion, cityId: record.originCityId }, "origin");
    setLocationFields(form, record && { country: record.country, region: record.region, cityId: record.cityId }, "destination");
    for (const name of ["originCountry", "originRegion", "originCityId", "destinationCountry", "destinationRegion", "destinationCityId"]) {
      if (record) form.elements[name].disabled = true;
    }
    editingRouteService = record?.service;
    form.querySelector("[data-two-way-option]").hidden = Boolean(record);
    form.elements.twoWay.disabled = Boolean(record);
    excludeSameCity();
    servicePicker.querySelector("[data-all-services-label]").hidden = Boolean(record);
    for (const option of serviceOptions) {
      option.checked = option.value === editingRouteService;
      option.disabled = Boolean(record);
      option.closest("label").hidden = Boolean(record) && !option.checked;
    }
    syncAllServices();
    form.elements.enabled.value = record?.enabled === 0 ? "false" : "true";
    form.elements.enabled.closest("label").hidden = session?.account.role !== "super_admin";
  } else setLocationFields(form, record);
  for (const name of ["id", "pin", "country"]) {
    if (form.elements[name]?.tagName === "INPUT") form.elements[name].readOnly = Boolean(record);
  }
  if (type === "coverage") form.elements.country.disabled = Boolean(record);
  if (record && type !== "routes") for (const field of form.elements) {
    if (field.name && record[field.name] != null && field.type !== "checkbox") field.value = record[field.name];
  }
  if (type === "coverage") {
    form.elements.outerArea.checked = Boolean(record?.outerArea);
    if (record?.outerArea) {
      const decimals = new Intl.NumberFormat("en", { style: "currency", currency: record.surchargeCurrency }).resolvedOptions().maximumFractionDigits;
      form.elements.surcharge.value = record.surchargeMinor / (10 ** decimals);
    }
    form.elements.outerArea.onchange = () => syncSurcharge(form);
    syncSurcharge(form);
  }
  const prerequisite = type === "states" && !availableCountries.length ? "Add a country first."
    : type === "cities" && !availableStates.length ? "Add a state first."
    : ["hubs", "coverage", "routes"].includes(type) && !availableCities.length ? "Add a city first." : "";
  form.querySelector("button").disabled = Boolean(prerequisite);
  status.textContent = prerequisite;
  find("#editor-title").textContent = (record ? "Edit " : "Add ") + editorNames[type];
  editor.showModal();
}

function makeRecordId(name, scope) {
  const slug = name.normalize("NFKD").toLowerCase().replace(/[^a-z0-9]+/g, "-").replace(/^-+|-+$/g, "").slice(0, 48).replace(/-+$/g, "");
  return (slug || "record") + "-" + scope.toLowerCase().replace(/[^a-z0-9]+/g, "").slice(0, 8) + "-" + crypto.randomUUID().slice(0, 6);
}

function handle(form, action) {
  form.addEventListener("submit", async event => {
    event.preventDefault();
    const button = form.querySelector("button");
    const status = form.querySelector('[role="status"]');
    button.disabled = true;
    status.textContent = "";
    try {
      const data = Object.fromEntries(new FormData(form));
      if (form.elements.cityId) {
        data.country = form.elements.country.value;
        data.region = form.elements.region.value;
        if (!data.cityId) throw new Error("Choose a country, state and city.");
      }
      if (["cities", "hubs"].includes(form.dataset.resource)) {
        for (const coordinate of ["latitude", "longitude"]) {
          data[coordinate] = data[coordinate] === "" ? null : Number(data[coordinate]);
        }
        if ((data.latitude === null) !== (data.longitude === null)) throw new Error("Enter both map coordinates or leave both blank.");
      }
      if (form.dataset.resource === "routes") {
        data.originCityId = form.elements.originCityId.value;
        data.cityId = form.elements.destinationCityId.value;
        data.country = form.elements.destinationCountry.value;
        data.region = form.elements.destinationRegion.value;
        data.services = editingRouteService ? [editingRouteService] : new FormData(form).getAll("services");
        data.twoWay = !editingRouteService && form.elements.twoWay.checked;
        if (!data.services.length) throw new Error("Select at least one service.");
        if (session?.account.role === "super_admin") data.enabled = form.elements.enabled.value === "true";
        else delete data.enabled;
        if (data.originCityId === data.cityId) throw new Error("Choose different origin and destination cities.");
      }
      if (form.dataset.resource === "coverage") {
        data.outerArea = form.elements.outerArea.checked;
      }
      if (["cities", "hubs"].includes(form.dataset.resource) && !data.id) {
        data.id = makeRecordId(data.city ?? data.name, data.country);
      }
      await action(data, status);
    }
    catch (error) { status.textContent = error.message; }
    finally { button.disabled = false; }
  });
}

function applyAccount({ account, expiresAt }) {
  if (!session) return;
  session.account = account;
  session.expiresAt = expiresAt;
  const { name, email, role, phone, jobTitle } = account;
  const profile = find("#profile-settings").elements;
  profile.name.value = name;
  profile.email.value = email;
  profile.phone.value = phone ?? "";
  profile.jobTitle.value = jobTitle ?? "";
  find("#account-name").textContent = name;
  find("#account-role").textContent = roleNames[role];
  find("#avatar").textContent = name.charAt(0).toUpperCase();
  find("#welcome").textContent = "Welcome, " + name;
  find("#profile-role").textContent = roleNames[role];
  find("#profile-expiry").textContent = dateLabel.format(new Date(expiresAt));
  find("#profile-scope").textContent = role === "super_admin" ? "Can publish network records and create staff accounts."
    : canPublish() ? "Can publish network records." : "Can view the published network and publication activity.";
  find("#publish").hidden = !canPublish();
  find("#readonly").hidden = canPublish();
  find('[data-view="access"]').hidden = role !== "super_admin";
}

handle(find("#profile-settings"), async (data, status) => {
  const form = find("#profile-settings");
  try {
    applyAccount(await api("admin/profile", "PUT", data));
    status.textContent = "Account details saved.";
  } finally {
    form.elements.currentPassword.value = "";
  }
});

handle(find("#password-settings"), async ({ currentPassword, newPassword, confirmPassword }) => {
  if (newPassword !== confirmPassword) throw new Error("The new passwords do not match.");
  await api("admin/password", "POST", { currentPassword, newPassword });
  const email = session.account.email;
  signOut();
  login.elements.email.value = email;
  login.querySelector('[role="status"]').textContent = "Password updated. Sign in with your new password.";
  login.elements.password.focus();
});

handle(find("#revoke-sessions"), async (_, status) => {
  await api("admin/revoke-other-sessions", "POST");
  status.textContent = "Other sessions signed out.";
});

handle(login, async data => {
  session = await api("admin/login", "POST", data);
  login.reset();
  applyAccount(session);
  find("#login-panel").hidden = true;
  find("#dashboard").hidden = false;
  showView("overview");
});

for (const button of document.querySelectorAll("[data-view], [data-open-view]")) {
  button.addEventListener("click", () => showView(button.dataset.view ?? button.dataset.openView));
}
for (const button of document.querySelectorAll("[data-editor]")) {
  button.addEventListener("click", () => openEditor(button.dataset.editor));
}
for (const view of ["overview", "network", "analytics"]) {
  find("#refresh-" + view).addEventListener("click", () => refresh(view));
}
find("#directory-filter").addEventListener("input", renderDirectory);
for (const button of networkSections) {
  button.addEventListener("click", () => selectNetworkSection(button));
}
find("#publish").addEventListener("click", () => openEditor(networkSection.dataset.networkSection));
find("#close-editor").addEventListener("click", () => editor.close());

handle(find("#accounts"), async data => {
  await api("admin/accounts", "POST", data);
  editor.close();
  await refresh("access");
  find("#access-status").textContent = "Account created.";
});
for (const form of editor.querySelectorAll("[data-resource]")) {
  handle(form, async data => {
    await api("admin/" + form.dataset.resource, "PUT", data);
    editor.close();
    await refresh("network");
    find("#network-status").textContent = "Published to the public website.";
  });
}
find("#logout").addEventListener("click", async () => {
  try { await api("admin/logout", "POST"); }
  catch { /* Clear the local session even if the server cannot be reached. */ }
  finally { signOut(); }
});
