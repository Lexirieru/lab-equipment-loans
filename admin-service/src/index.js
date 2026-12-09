// admin-service: read-write API for lab staff (laboran).
// Every route lives under /admin so a load balancer can route /admin/*
// to this service and everything else to catalog-service.
const os = require("os");
const express = require("express");
const db = require("./db");
const equipment = require("./equipment");
const page = require("./page");

const app = express();
const PORT = Number(process.env.PORT || 8080);
const VERSION = process.env.APP_VERSION || "dev";
const INSTANCE = os.hostname(); // the ECS task / container that served the request
const router = express.Router();

app.disable("x-powered-by");
app.use(express.json({ limit: "10kb" }));
app.use((req, res, next) => {
  res.set({
    "X-Served-By": INSTANCE,
    "X-Content-Type-Options": "nosniff",
    "X-Frame-Options": "DENY",
    "Referrer-Policy": "no-referrer",
  });
  next();
});

// Only positive integers are valid ids, so "1 OR 1=1" and similar input
// is rejected before it reaches the database.
router.param("id", (req, res, next, id) => {
  if (!/^\d{1,10}$/.test(id)) return res.status(400).json({ error: "id must be a positive integer" });
  next();
});

router.get("/health", (req, res) =>
  res.json({ service: "admin-service", status: "ok", version: VERSION, instance: INSTANCE }));

router.get("/", (req, res) => res.type("html").send(page()));

// CRUD endpoints for the equipment entity
router.post("/api/equipment", async (req, res, next) => {
  try {
    res.status(201).json(await equipment.create(req.body));
  } catch (err) { next(err); }
});

router.get("/api/equipment", async (req, res, next) => {
  try {
    res.json(await equipment.list());
  } catch (err) { next(err); }
});

router.get("/api/equipment/:id", async (req, res, next) => {
  try {
    const item = await equipment.get(req.params.id);
    item ? res.json(item) : res.status(404).json({ error: "Equipment not found" });
  } catch (err) { next(err); }
});

router.put("/api/equipment/:id", async (req, res, next) => {
  try {
    const item = await equipment.update(req.params.id, req.body);
    item ? res.json(item) : res.status(404).json({ error: "Equipment not found" });
  } catch (err) { next(err); }
});

router.delete("/api/equipment/:id", async (req, res, next) => {
  try {
    (await equipment.remove(req.params.id))
      ? res.status(204).end()
      : res.status(404).json({ error: "Equipment not found" });
  } catch (err) { next(err); }
});

app.use("/admin", router);
app.get("/", (req, res) => res.redirect("/admin"));
app.use((req, res) => res.status(404).json({ error: "Not found" }));

app.use((err, req, res, next) => {
  if (err instanceof equipment.ValidationError) return res.status(400).json({ error: err.message });
  if (err.code === "ER_DUP_ENTRY") return res.status(409).json({ error: "asset_code already exists" });
  if (err.type === "entity.parse.failed") return res.status(400).json({ error: "Request body must be valid JSON" });
  if (err.type === "entity.too.large") return res.status(413).json({ error: "Request body too large" });
  console.error(err);
  res.status(500).json({ error: "Internal server error" });
});

let server;
async function start() {
  for (let attempt = 1; ; attempt++) {
    try {
      await db.init();
      break;
    } catch (err) {
      console.error(`DB connection failed (attempt ${attempt}): ${err.message}`);
      if (attempt >= 20) process.exit(1);
      await new Promise((r) => setTimeout(r, 3000));
    }
  }
  server = app.listen(PORT, () =>
    console.log(`admin-service ${VERSION} listening on port ${PORT} (instance ${INSTANCE}, db host ${db.config.host})`));
}

// ECS sends SIGTERM before stopping a task: finish in-flight requests, then exit.
process.on("SIGTERM", () => {
  console.log("SIGTERM received, shutting down");
  if (!server) process.exit(0);
  server.close(async () => {
    await db.close();
    process.exit(0);
  });
  setTimeout(() => process.exit(0), 10000).unref();
});

start();
