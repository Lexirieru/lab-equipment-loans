// catalog-service: read-only view of lab equipment for students.
// It never writes to the database; all changes go through admin-service.
const os = require("os");
const express = require("express");
const mysql = require("mysql2/promise");
const swaggerUi = require("swagger-ui-express");
const openapi = require("./openapi.json");

const PORT = Number(process.env.PORT || 8080);
const VERSION = process.env.APP_VERSION || "dev";
const INSTANCE = os.hostname(); // the ECS task / container that served the request
const pool = mysql.createPool({
  host: process.env.APP_DB_HOST || "localhost",
  port: Number(process.env.APP_DB_PORT || 3306),
  user: process.env.APP_DB_USER || "admin",
  password: process.env.APP_DB_PASSWORD || "",
  database: process.env.APP_DB_NAME || "equipment_loans",
  connectionLimit: 5,
  dateStrings: true,
});

// Students see availability, not who borrowed what.
const PUBLIC_COLUMNS = "id, asset_code, name, category, location, status, due_date";

async function listEquipment() {
  try {
    const [rows] = await pool.query(`SELECT ${PUBLIC_COLUMNS} FROM equipment ORDER BY id`);
    return rows;
  } catch (err) {
    // Table is created by admin-service on its first start.
    if (err.code === "ER_NO_SUCH_TABLE" || err.code === "ER_BAD_DB_ERROR") return [];
    throw err;
  }
}

const esc = (s) => String(s ?? "").replace(/[&<>"]/g, (c) => ({ "&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;" }[c]));

const app = express();
app.disable("x-powered-by");
app.use((req, res, next) => {
  res.set({
    "X-Served-By": INSTANCE,
    "X-Content-Type-Options": "nosniff",
    "X-Frame-Options": "DENY",
    "Referrer-Policy": "no-referrer",
  });
  next();
});

// The catalog is read-only: any write method is refused here.
app.all("/api/*", (req, res, next) => {
  if (req.method === "GET" || req.method === "HEAD") return next();
  res.set("Allow", "GET, HEAD").status(405).json({ error: "catalog-service is read-only" });
});

app.param("id", (req, res, next, id) => {
  if (!/^\d{1,10}$/.test(id)) return res.status(400).json({ error: "id must be a positive integer" });
  next();
});

// API documentation (Swagger UI) for both services, served on the public side.
app.get("/docs/openapi.json", (req, res) => res.json(openapi));
app.use("/docs", swaggerUi.serve, swaggerUi.setup(openapi, { customSiteTitle: "Lab Equipment Loans API" }));

app.get("/health", (req, res) =>
  res.json({ service: "catalog-service", status: "ok", version: VERSION, instance: INSTANCE }));

app.get("/api/equipment", async (req, res, next) => {
  try {
    res.json(await listEquipment());
  } catch (err) { next(err); }
});

app.get("/api/equipment/:id", async (req, res, next) => {
  try {
    const [rows] = await pool.query(`SELECT ${PUBLIC_COLUMNS} FROM equipment WHERE id = ?`, [req.params.id]);
    rows[0] ? res.json(rows[0]) : res.status(404).json({ error: "Equipment not found" });
  } catch (err) { next(err); }
});

app.get("/", async (req, res, next) => {
  try {
    const items = await listEquipment();
    const available = items.filter((i) => i.status === "available").length;
    res.type("html").send(`<!doctype html>
<html lang="en"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width, initial-scale=1">
<title>Lab Equipment Catalog</title>
<style>
  body { font-family: system-ui, sans-serif; margin: 0; background: #f5f6f8; color: #1d2330; }
  header { background: #232f3e; color: #fff; padding: 16px 24px; display: flex; justify-content: space-between; align-items: center; }
  header a { color: #ffb347; text-decoration: none; }
  main { max-width: 900px; margin: 24px auto; padding: 0 16px; }
  table { width: 100%; border-collapse: collapse; background: #fff; border-radius: 8px; box-shadow: 0 1px 3px rgba(0,0,0,.08); }
  th, td { padding: 10px; border-bottom: 1px solid #eef0f3; text-align: left; font-size: 14px; }
  .status { padding: 2px 8px; border-radius: 10px; font-size: 12px; }
  .available { background: #dff3e4; } .borrowed { background: #ffe7c2; } .maintenance { background: #e3e6ea; }
</style></head>
<body>
<header><strong>Lab Equipment Catalog</strong><span><a href="/docs">API docs</a> &nbsp; <a href="/admin">Administrator link</a></span></header>
<main>
  <p>${available} of ${items.length} items available to borrow.</p>
  <table>
    <thead><tr><th>Asset</th><th>Name</th><th>Category</th><th>Location</th><th>Status</th><th>Due back</th></tr></thead>
    <tbody>${items.map((i) => `<tr><td>${esc(i.asset_code)}</td><td>${esc(i.name)}</td><td>${esc(i.category)}</td>
      <td>${esc(i.location)}</td><td><span class="status ${i.status}">${i.status}</span></td><td>${esc(i.due_date)}</td></tr>`).join("")
      || '<tr><td colspan="6">No equipment listed yet.</td></tr>'}</tbody>
  </table>
  <p style="color:#8a8f98;font-size:12px">Served by ${esc(INSTANCE)} | version ${esc(VERSION)}</p>
</main></body></html>`);
  } catch (err) { next(err); }
});

app.use((req, res) => res.status(404).json({ error: "Not found" }));

app.use((err, req, res, next) => {
  console.error(err);
  res.status(500).json({ error: "Internal server error" });
});

const server = app.listen(PORT, () =>
  console.log(`catalog-service ${VERSION} listening on port ${PORT} (instance ${INSTANCE}, db host ${process.env.APP_DB_HOST || "localhost"})`));

// ECS sends SIGTERM before stopping a task: finish in-flight requests, then exit.
process.on("SIGTERM", () => {
  console.log("SIGTERM received, shutting down");
  server.close(async () => {
    await pool.end().catch(() => {});
    process.exit(0);
  });
  setTimeout(() => process.exit(0), 10000).unref();
});
