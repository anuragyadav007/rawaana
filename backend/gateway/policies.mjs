const staff = ["super_admin", "admin", "staff"];
const publishers = ["super_admin", "admin"];
const owners = ["super_admin"];

export const apiRoutes = [
  ...["hubs", "hubs/:id", "cities", "coverage", "coverage/suggestions", "routes", "route-map"].map(path => ({
    method: "GET", path: "/api/v1/" + path, upstream: "operations", access: "public", quota: "public"
  })),
  { method: "GET", path: "/api/v1/network/revision", upstream: "operations", access: "public", quota: "network-watch" },
  { method: "POST", path: "/api/v1/admin/login", upstream: "identity", access: "public", quota: "sign-in" },
  { method: "POST", path: "/api/v1/hub/login", upstream: "identity", access: "public", quota: "sign-in" },
  ...[["GET", "session"], ["GET", "dashboard"], ["POST", "logout"], ["POST", "password", "credentials"],
    ["GET", "kyc"], ["PUT", "kyc", "credentials", 900 * 1024]].map(([method, path, quota, bodyLimit]) => ({
    method, path: "/api/v1/hub/" + path, upstream: "identity", access: "admin",
    sessionPath: "/api/v1/hub/session", roles: ["hub_manager"], quota: quota ?? "admin", bodyLimit
  })),
  ...[
    ["GET", "session", staff], ["POST", "logout", staff], ["PUT", "profile", staff],
    ["POST", "password", staff, "credentials"], ["POST", "revoke-other-sessions", staff],
    ["GET", "accounts", owners], ["POST", "accounts", owners, "credentials"],
    ["GET", "hub-managers", owners], ["POST", "hub-managers", owners, "credentials"],
    ["GET", "hub-managers/:id", owners], ["PUT", "hub-managers/:id/status", owners],
    ["POST", "hub-managers/:id/password", owners, "credentials"],
    ["GET", "hub-managers/:id/kyc", owners],
    ["GET", "hub-managers/:id/kyc/document", owners],
    ["GET", "hub-managers/:id/kyc/selfie", owners],
    ["PUT", "hub-managers/:id/kyc/review", owners]
  ].map(([method, path, roles, quota]) => ({
    method, path: "/api/v1/admin/" + path, upstream: "identity", access: "admin", roles, quota: quota ?? "admin"
  })),
  ...[
    ["GET", "overview", staff], ["GET", "network", staff], ["PUT", "network-status", owners],
    ...["countries", "states", "cities", "hubs", "coverage", "routes"].map(path => ["PUT", path, publishers])
  ].map(([method, path, roles]) => ({
    method, path: "/api/v1/admin/" + path, upstream: "operations", access: "admin", roles, quota: "admin"
  })),
  // These contracts are reserved until their service can enforce OTP or intake rules.
  ...["lookup", "challenge", "verify", "location"].map(path => ({
    method: "POST", path: "/api/v1/tracking/" + path, access: "pending", quota: "tracking"
  })),
  { method: "POST", path: "/api/v1/franchise/applications", access: "pending", quota: "intake" }
];
