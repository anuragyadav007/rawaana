import { createCipheriv, createDecipheriv, randomBytes } from "node:crypto";

const documentTypes = new Set(["Driving licence", "Passport", "Voter ID", "PAN card"]);
const media = new Map([
  ["image/jpeg", [Buffer.from([0xff, 0xd8, 0xff]), "jpg"]],
  ["image/png", [Buffer.from("89504e470d0a1a0a", "hex"), "png"]],
  ["application/pdf", [Buffer.from("%PDF-"), "pdf"]]
]);
const maxFileBytes = 320 * 1024;
const maxRequestBytes = 900 * 1024;
const clean = (value, max) => typeof value === "string" && value.length <= max ? value.trim() : "";

function upload(value, kind) {
  const format = media.get(value?.contentType);
  if (!format || (kind === "selfie" && value.contentType === "application/pdf") ||
      typeof value.base64 !== "string" || value.base64.length > Math.ceil(maxFileBytes / 3) * 4) return null;
  const bytes = Buffer.from(value.base64, "base64");
  if (bytes.length > maxFileBytes || bytes.toString("base64") !== value.base64 ||
      !bytes.subarray(0, format[0].length).equals(format[0])) return null;
  return { contentType: value.contentType, base64: value.base64, filename: kind + "." + format[1] };
}

export function createHubKyc({ db, readBody, transaction, event, adminSession, activeManager }) {
  db.exec(`CREATE TABLE IF NOT EXISTS hub_manager_kyc (
    account_id TEXT PRIMARY KEY REFERENCES hub_managers(id),
    revision INTEGER NOT NULL, status TEXT NOT NULL CHECK(status IN ('pending', 'approved', 'changes_requested')),
    ciphertext BLOB NOT NULL, submitted_at INTEGER NOT NULL,
    reviewed_at INTEGER, review_note TEXT NOT NULL DEFAULT ''
  )`);
  const configuredKey = process.env.HUB_KYC_ENCRYPTION_KEY ?? "";
  const key = /^[a-f0-9]{64}$/i.test(configuredKey) ? Buffer.from(configuredKey, "hex") : null;
  const get = db.prepare("SELECT * FROM hub_manager_kyc WHERE account_id=?");
  const aad = (id, revision) => Buffer.from(`hub-kyc:${id}:${revision}`);
  function encrypt(id, revision, data) {
    const iv = randomBytes(12);
    const cipher = createCipheriv("aes-256-gcm", key, iv);
    cipher.setAAD(aad(id, revision));
    const ciphertext = Buffer.concat([cipher.update(JSON.stringify(data), "utf8"), cipher.final()]);
    return Buffer.concat([iv, cipher.getAuthTag(), ciphertext]);
  }
  function decrypt(row) {
    const bytes = Buffer.from(row.ciphertext);
    const decipher = createDecipheriv("aes-256-gcm", key, bytes.subarray(0, 12));
    decipher.setAAD(aad(row.account_id, row.revision));
    decipher.setAuthTag(bytes.subarray(12, 28));
    return JSON.parse(Buffer.concat([decipher.update(bytes.subarray(28)), decipher.final()]));
  }
  function summary(row, data) {
    if (!row) return { status: "not_submitted", revision: 0 };
    const { holder, bankName, ifsc, accountNumber } = data.bank;
    return {
      status: row.status, revision: row.revision, submittedAt: row.submitted_at, reviewedAt: row.reviewed_at,
      reviewNote: row.review_note, documentType: data.documentType,
      bank: { holder, bankName, ifsc, lastFour: accountNumber.slice(-4) }
    };
  }

  return {
    async manager(req, send, token, account) {
      if (account.must_change_password) return send(403, { error: "password_change_required" });
      if (!key) return send(503, { error: "kyc_unavailable" });
      const row = get.get(account.id);
      if (req.method === "GET") return send(200, { kyc: summary(row, row && decrypt(row)) });
      if (req.method !== "PUT") return send(404, { error: "not_found" });
      const body = await readBody(req, maxRequestBytes);
      if (!activeManager(token)) return send(401, { error: "authentication_required" });
      const document = upload(body.document, "document");
      const selfie = upload(body.selfie, "selfie");
      const bank = {
        holder: clean(body.bank?.holder, 120), bankName: clean(body.bank?.bankName, 120),
        ifsc: clean(body.bank?.ifsc, 11).toUpperCase(), accountNumber: clean(body.bank?.accountNumber, 18)
      };
      if (!documentTypes.has(body.documentType) || !document || !selfie || body.consent !== true ||
          !bank.holder || !bank.bankName || !/^[A-Z]{4}0[A-Z0-9]{6}$/.test(bank.ifsc) || !/^\d{6,18}$/.test(bank.accountNumber)) {
        return send(400, { error: "invalid_kyc_submission" });
      }
      const latest = get.get(account.id);
      if ((latest?.revision ?? 0) !== body.revision || latest?.status === "pending") return send(409, { error: "kyc_changed" });
      const revision = (latest?.revision ?? 0) + 1;
      const data = { documentType: body.documentType, document, selfie, bank };
      const now = Date.now();
      transaction(() => {
        db.prepare(`INSERT INTO hub_manager_kyc (account_id, revision, status, ciphertext, submitted_at)
          VALUES (?, ?, 'pending', ?, ?) ON CONFLICT(account_id) DO UPDATE SET
          revision=excluded.revision, status='pending', ciphertext=excluded.ciphertext,
          submitted_at=excluded.submitted_at, reviewed_at=NULL, review_note=''`)
          .run(account.id, revision, encrypt(account.id, revision, data), now);
        event(account.id, account.id, "kyc_submitted");
      });
      return send(200, { kyc: summary(get.get(account.id), data) });
    },
    async admin(req, send, token, admin, accountId, action) {
      if (!key) return send(503, { error: "kyc_unavailable" });
      const row = get.get(accountId);
      if (!action && req.method === "GET") return send(200, { kyc: summary(row, row && decrypt(row)) });
      if (!row) return send(404, { error: "not_found" });
      if ((action === "document" || action === "selfie") && req.method === "GET") {
        event(accountId, admin.id, "kyc_" + action + "_accessed");
        return send(200, { file: decrypt(row)[action] });
      }
      if (action !== "review" || req.method !== "PUT") return send(404, { error: "not_found" });
      const body = await readBody(req);
      if (!adminSession(token)) return send(401, { error: "authentication_required" });
      const note = clean(body.note, 500);
      if (!["approved", "changes_requested"].includes(body.status) || (body.status === "changes_requested" && !note)) {
        return send(400, { error: "invalid_kyc_review" });
      }
      const latest = get.get(accountId);
      if (latest.status !== "pending" || latest.revision !== body.revision) return send(409, { error: "kyc_changed" });
      transaction(() => {
        db.prepare("UPDATE hub_manager_kyc SET status=?, reviewed_at=?, review_note=? WHERE account_id=?")
          .run(body.status, Date.now(), note, accountId);
        event(accountId, admin.id, "kyc_" + body.status);
      });
      return send(200, { kyc: summary(get.get(accountId), decrypt(latest)) });
    }
  };
}
