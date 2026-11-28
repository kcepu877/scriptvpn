// /usr/local/sbin/apisellvpn/server.js
// id-alm: format lama (?auth=) → API strict HMAC (:9000)

const express = require("express");
const axios   = require("axios");
const crypto  = require("crypto");
const fs      = require("fs");

const app  = express();
const PORT = 5888;

const API_BASE    = "http://127.0.0.1:9000";
const KEY_PATH    = "/etc/api/key";
const SECRET_PATH = "/etc/api/secret";

// ---------- Baca kredensial ----------
var API_TOKEN  = null;
var API_SECRET = null;

function loadCredentials() {
  if (!fs.existsSync(KEY_PATH) || !fs.existsSync(SECRET_PATH)) {
    console.error("[cred] FATAL: /etc/api/key atau /etc/api/secret tidak ada");
    process.exit(1);
  }
  API_TOKEN  = fs.readFileSync(KEY_PATH, "utf8").trim();
  API_SECRET = fs.readFileSync(SECRET_PATH, "utf8").trim();
  if (!API_TOKEN || !API_SECRET) {
    console.error("[cred] FATAL: file key/secret kosong");
    process.exit(1);
  }
  console.log("[cred] OK — token (" + API_TOKEN.slice(0,8) + "...) & secret (" + API_SECRET.slice(0,8) + "...)");
}

loadCredentials();

// ---------- HMAC Signature ----------
function signRequest(method, uriPath, queryString, body) {
  var ts       = Math.floor(Date.now() / 1000).toString();
  var nonce    = crypto.randomBytes(16).toString("hex");
  var bodySha  = crypto.createHash("sha256").update(body || "").digest("hex");
  var tokSha   = crypto.createHash("sha256").update(API_TOKEN).digest("hex");
  var canon    = [method, uriPath, queryString, ts, nonce, bodySha, tokSha].join("\n");
  var canonSha = crypto.createHash("sha256").update(canon).digest("hex");
  var sig      = crypto.createHmac("sha256", API_SECRET)
                       .update("ASv5.5:" + ts + ":" + canonSha)
                       .digest("hex");
  return {
    "Authorization":    "Bearer " + API_TOKEN,
    "X-Content-SHA256": bodySha,
    "X-Timestamp":      ts,
    "X-Nonce":          nonce,
    "X-Signature":      sig,
  };
}

// ---------- Request helper ----------
async function apiRequest(method, uriPath, bodyObj) {
  var bodyStr = bodyObj ? JSON.stringify(bodyObj) : "";
  var headers = signRequest(method, uriPath, "", bodyStr);
  var cfg = { headers: headers, timeout: 15000 };
  if (bodyStr) {
    headers["Content-Type"] = "application/json";
    headers["X-Idempotency-Key"] = crypto.randomBytes(8).toString("hex");
    return axios.post(API_BASE + uriPath, bodyStr, cfg);
  }
  if (method === "GET")    return axios.get(API_BASE + uriPath, cfg);
  if (method === "DELETE") return axios.delete(API_BASE + uriPath, cfg);
  if (method === "PUT")    return axios.put(API_BASE + uriPath, "", cfg);
  return axios.request({ method: method, url: API_BASE + uriPath, headers: headers, timeout: 15000 });
}

// ---------- Helpers format response ----------
function fmtDate(iso) {
  if (!iso) return "";
  var d = new Date(iso);
  var p = function (n) { return String(n).padStart(2, "0"); };
  return p(d.getDate()) + "-" + p(d.getMonth() + 1) + "-" + d.getFullYear();
}

function fmtQuota(bytes) {
  if (!bytes) return "0 GB";
  var gb = bytes / (1024 * 1024 * 1024);
  return (Math.round(gb * 100) / 100) + " GB";
}

function toNonTls(link) {
  if (!link) return "";
  if (link.indexOf("vmess://") === 0) {
    try {
      var obj = JSON.parse(Buffer.from(link.slice(8), "base64").toString("utf8"));
      obj.port = "80"; obj.tls = ""; obj.sni = "";
      return "vmess://" + Buffer.from(JSON.stringify(obj)).toString("base64");
    } catch (e) { return ""; }
  }
  return link.replace(/security=tls/g, "security=none").replace(/sni=[^&]+/g, "").replace(/:\d+/g, ":80");
}

function buildResponse(proto, acc, links, password, domain) {
  var data = {
    username:  acc.username,
    password:  password || acc.secret || "",
    domain:    domain,
    ns_domain: "ns." + domain,
    uuid:      acc.secret,
    quota:     fmtQuota(acc.quota_bytes),
    ip_limit:  String(acc.limit_ip || 0),
    expired:   fmtDate(acc.expired_at),
    pubkey:    "",
    isp:       ""
  };
  if (proto === "vmess") {
    data.vmess_tls_link    = links.ws_tls   || "";
    data.vmess_grpc_link   = links.grpc_tls || "";
    data.vmess_nontls_link = toNonTls(links.ws_tls || "");
  } else if (proto === "vless") {
    data.vless_tls_link    = links.ws_tls   || "";
    data.vless_grpc_link   = links.grpc_tls || "";
    data.vless_nontls_link = toNonTls(links.ws_tls || "");
  } else if (proto === "trojan") {
    data.trojan_tls_link     = links.ws_tls   || "";
    data.trojan_grpc_link    = links.grpc_tls || "";
    data.trojan_nontls_link1 = toNonTls(links.ws_tls || "");
  }
  return data;
}

function extractError(err) {
  if (!err || !err.response || !err.response.data) return err.message || "Failed";
  var d = err.response.data;
  if (d.error && d.error.details && d.error.details.length > 0)
    return d.error.details.map(function (x) { return x.field + ": " + x.message; }).join("; ");
  if (d.error && d.error.message) return d.error.message;
  if (d.message) return d.message;
  return "Failed";
}

// ---------- Handler generik ----------
function handler(action, proto) {
  return async function (req, res) {
    var auth    = req.query.auth;
    var user    = req.query.user;
    var password= req.query.password;
    var exp     = req.query.exp;
    var quota   = req.query.quota;
    var iplimit = req.query.iplimit;

    if (!API_TOKEN)     return res.status(500).json({ status: "error", message: "credential not loaded" });
    if (auth !== API_TOKEN) return res.status(403).json({ status: "error", message: "Unauthorized" });

    var domain = req.hostname;

    try {
      // ========== DELETE ==========
      if (action === "delete") {
        if (!user) return res.status(400).json({ status: "error", message: "Missing user" });
        var rDel = await apiRequest("DELETE", "/api/accounts/" + proto + "/" + user, null);
        if (!rDel.data.success) return res.json({ status: "error", message: rDel.data.message || "Delete failed" });
        return res.json({ status: "success", message: "Akun " + proto + " " + user + " dihapus" });
      }

      // ========== TRIAL ==========
      if (action === "trial") {
        var bodyTrial = { duration: (exp || 1) + "d", quota: Number(quota || 1), limit_ip: Number(iplimit || 1) };
        if (proto === "ssh" && password) bodyTrial.password = password;
        var rTr = await apiRequest("POST", "/api/trials/" + proto, bodyTrial);
        if (!rTr.data.success) return res.json({ status: "error", message: rTr.data.message || "Trial failed" });
        var td = rTr.data.data || {};
        var accTr = td.account || td;
        var cfgTr = td.config || {};
        return res.json({
          status: "success",
          message: "Trial " + proto + " berhasil",
          data: buildResponse(proto, accTr, cfgTr.transports || {}, password, domain)
        });
      }

      // ========== RENEW ==========
      if (action === "renew") {
        if (!user || !exp) return res.status(400).json({ status: "error", message: "Missing user/exp" });
        var bodyRenew = { days: Number(exp) };
        if (quota)   bodyRenew.quota    = Number(quota);
        if (iplimit) bodyRenew.limit_ip = Number(iplimit);
        var rRenew = await apiRequest("POST", "/api/accounts/" + proto + "/" + user + "/renew", bodyRenew);
        if (!rRenew.data.success) return res.json({ status: "error", message: rRenew.data.message || "Renew failed" });
        var accRenew = rRenew.data.data;
        var rCfgRenew = await apiRequest("GET", "/api/config/" + proto + "/" + user, null);
        var cRD = (rCfgRenew.data && rCfgRenew.data.data) ? rCfgRenew.data.data : {};
        return res.json({
          status: "success",
          message: "Renew " + proto + " berhasil untuk " + accRenew.username,
          data: buildResponse(proto, accRenew, cRD.transports || {}, password, domain)
        });
      }

      // ========== CREATE ==========
      if (!user || !exp) return res.status(400).json({ status: "error", message: "Missing user/exp" });
      if (!/^[\w-]{1,32}$/.test(user)) return res.status(400).json({ status: "error", message: "Invalid username" });

      var bodyCreate = { username: user, days: Number(exp), quota: Number(quota || 0), limit_ip: Number(iplimit || 0) };
      if ((proto === "ssh" || proto === "noobz") && password) bodyCreate.password = password;

      var rCreate = await apiRequest("POST", "/api/accounts/" + proto, bodyCreate);
      if (!rCreate.data.success) return res.json({ status: "error", message: rCreate.data.message || "Create failed" });
      var accCreate = rCreate.data.data;

      var rCfgCreate = await apiRequest("GET", "/api/config/" + proto + "/" + user, null);
      var cCD = (rCfgCreate.data && rCfgCreate.data.data) ? rCfgCreate.data.data : {};
      return res.json({
        status: "success",
        message: "Akun " + proto + " berhasil dibuat untuk " + accCreate.username,
        data: buildResponse(proto, accCreate, cCD.transports || {}, password, domain)
      });

    } catch (e) {
      return res.status(500).json({ status: "error", message: extractError(e) });
    }
  };
}

// ---------- Routes ----------
var PROTOCOLS = ["ssh", "vmess", "vless", "trojan", "noobz"];
PROTOCOLS.forEach(function (p) {
  app.get("/create" + p, handler("create", p));
  app.get("/trial"  + p, handler("trial",  p));
  app.get("/renew"  + p, handler("renew",  p));
  app.get("/delete" + p, handler("delete", p));
});

const { execFile } = require("child_process");
function handleShadowsocks(action) {
  return function (req, res) {
    if (!API_TOKEN) return res.status(500).json({ status: "error", message: "credential not loaded" });
    if (req.query.auth !== API_TOKEN) return res.status(403).json({ status: "error", message: "Unauthorized" });

    var user = req.query.user || "";
    var exp = String(req.query.exp || "1");
    var quota = String(req.query.quota || "0");
    var iplimit = String(req.query.iplimit || "0");

    if (action !== "trial" && !user) {
      return res.status(400).json({ status: "error", message: "Missing user" });
    }
    if (user && !/^[a-zA-Z0-9_]{1,32}$/.test(user)) {
      return res.status(400).json({ status: "error", message: "Invalid username" });
    }

    var args = action === "trial"
      ? ["trial", exp, quota, iplimit]
      : action === "create"
        ? ["create", user, exp, quota, iplimit]
        : action === "renew"
          ? ["renew", user, exp]
          : ["delete", user];

    execFile("/usr/local/sbin/ss-manager.py", args, { timeout: 25000 }, function (err, stdout) {
      if (err) return res.status(500).json({ status: "error", message: err.message });
      try {
        return res.json(JSON.parse(stdout));
      } catch (e) {
        return res.status(500).json({ status: "error", message: "Invalid SS manager output" });
      }
    });
  };
}
app.get("/createshadowsocks", handleShadowsocks("create"));
app.get("/trialshadowsocks",  handleShadowsocks("trial"));
app.get("/renewshadowsocks",  handleShadowsocks("renew"));
app.get("/deleteshadowsocks", handleShadowsocks("delete"));

// ---------- Config ----------
app.get("/config/:proto/:user", async function (req, res) {
  if (req.query.auth !== API_TOKEN) return res.status(403).json({ status: "error", message: "Unauthorized" });
  try {
    var r = await apiRequest("GET", "/api/config/" + req.params.proto + "/" + req.params.user, null);
    if (!r.data.success) return res.json({ status: "error", message: r.data.message || "Failed" });
    return res.json({ status: "success", data: r.data.data });
  } catch (e) { return res.status(500).json({ status: "error", message: extractError(e) }); }
});

// ---------- List ----------
app.get("/list", async function (req, res) {
  if (req.query.auth !== API_TOKEN) return res.status(403).json({ status: "error", message: "Unauthorized" });
  var proto = req.query.proto || "vless";
  try {
    var r = await apiRequest("GET", "/api/accounts/" + proto, null);
    if (!r.data.success) return res.json({ status: "error", message: r.data.message || "Failed" });
    return res.json({ status: "success", data: r.data.data });
  } catch (e) { return res.status(500).json({ status: "error", message: extractError(e) }); }
});

// ---------- Health ----------
app.get("/health", function (req, res) {
  res.json({
    status: "ok", service: "apisellvpn-hmac",
    upstream: API_BASE, security: "strict-hmac",
    node_version: process.version
  });
});

app.listen(PORT, "0.0.0.0", function () {
  console.log("apisellvpn-hmac listen di :" + PORT);
  console.log("Node: " + process.version);
});
