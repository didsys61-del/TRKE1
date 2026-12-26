import express from "express";
import http from "node:http";
import cors from "cors";
import pg from "pg";
import bcrypt from "bcryptjs";
import jwt from "jsonwebtoken";
import { Server } from "socket.io";
import rateLimit from "express-rate-limit";
import { S3Client, PutObjectCommand, GetObjectCommand, HeadObjectCommand } from "@aws-sdk/client-s3";
import { getSignedUrl } from "@aws-sdk/s3-request-presigner";
import { randomUUID, createHmac } from "node:crypto";

const { Pool } = pg;
const app = express();
const server = http.createServer(app);
const io = new Server(server, { cors: { origin: process.env.CORS_ORIGIN || "*", methods: ["GET","POST"] } });
const pool = new Pool({ connectionString: process.env.DATABASE_URL, ssl: process.env.DATABASE_URL?.includes("railway") ? { rejectUnauthorized: false } : undefined });
const PORT = Number(process.env.PORT || 8080);
const mediaEndpoint = process.env.MEDIA_S3_ENDPOINT || (process.env.R2_ACCOUNT_ID ? `https://${process.env.R2_ACCOUNT_ID}.r2.cloudflarestorage.com` : "");
const mediaBucket = process.env.MEDIA_S3_BUCKET || process.env.R2_BUCKET || "";
const mediaRegion = process.env.MEDIA_S3_REGION || "auto";
const mediaAccessKey = process.env.MEDIA_S3_ACCESS_KEY_ID || process.env.R2_ACCESS_KEY_ID || "";
const mediaSecretKey = process.env.MEDIA_S3_SECRET_ACCESS_KEY || process.env.R2_SECRET_ACCESS_KEY || "";
const mediaConfigured = Boolean(mediaEndpoint && mediaBucket && mediaAccessKey && mediaSecretKey);
const mediaStore = mediaConfigured ? new S3Client({
  region: mediaRegion,
  endpoint: mediaEndpoint,
  forcePathStyle: false,
  credentials: { accessKeyId: mediaAccessKey, secretAccessKey: mediaSecretKey }
}) : null;
const JWT_SECRET = process.env.JWT_SECRET;
if (!JWT_SECRET) console.warn("WARNING: JWT_SECRET is not configured");

app.use(cors({ origin: process.env.CORS_ORIGIN || "*" }));
app.use(express.json({ limit: "128kb" }));
app.use("/auth/login", rateLimit({ windowMs: 15 * 60 * 1000, limit: 30 }));
const auth = (req,res,next) => {
  try {
    const token = (req.headers.authorization || "").replace(/^Bearer\s+/i, "");
    const data = jwt.verify(token, JWT_SECRET);
    req.user = data; next();
  } catch { res.status(401).json({ error: "غير مصرح، يرجى تسجيل الدخول" }); }
};
const managerOnly = (req,res,next) => req.user?.role === "manager" ? next() : res.status(403).json({error:"هذه العملية للمدير فقط"});
const isFieldRole = role => role === "driver" || role === "employee";
const asyncRoute = fn => (req,res,next) => Promise.resolve(fn(req,res,next)).catch(next);

async function initDb() {
  await pool.query(`
    CREATE TABLE IF NOT EXISTS users (
      id BIGSERIAL PRIMARY KEY, username TEXT UNIQUE NOT NULL,
      password_hash TEXT NOT NULL, full_name TEXT NOT NULL,
      role TEXT NOT NULL CHECK(role IN ('manager','driver','employee')),
      active BOOLEAN NOT NULL DEFAULT TRUE, created_at TIMESTAMPTZ NOT NULL DEFAULT NOW()
    );
    ALTER TABLE users DROP CONSTRAINT IF EXISTS users_role_check;
    ALTER TABLE users ADD CONSTRAINT users_role_check CHECK(role IN ('manager','driver','employee'));
    CREATE TABLE IF NOT EXISTS locations (
      id BIGSERIAL PRIMARY KEY, driver_id BIGINT NOT NULL REFERENCES users(id) ON DELETE CASCADE,
      latitude DOUBLE PRECISION NOT NULL, longitude DOUBLE PRECISION NOT NULL,
      accuracy DOUBLE PRECISION, speed_kmh DOUBLE PRECISION, heading DOUBLE PRECISION,
      recorded_at TIMESTAMPTZ NOT NULL DEFAULT NOW()
    );
    ALTER TABLE locations ADD COLUMN IF NOT EXISTS speed_kmh DOUBLE PRECISION;
    ALTER TABLE locations ADD COLUMN IF NOT EXISTS heading DOUBLE PRECISION;
    CREATE INDEX IF NOT EXISTS locations_driver_time_idx ON locations(driver_id, recorded_at DESC);
    CREATE TABLE IF NOT EXISTS driver_shifts (
      id BIGSERIAL PRIMARY KEY,
      driver_id BIGINT NOT NULL REFERENCES users(id),
      start_at TIMESTAMPTZ NOT NULL,
      end_at TIMESTAMPTZ NOT NULL,
      status TEXT NOT NULL DEFAULT 'scheduled' CHECK(status IN ('scheduled','active','completed','cancelled')),
      started_at TIMESTAMPTZ,
      ended_at TIMESTAMPTZ,
      created_by BIGINT NOT NULL REFERENCES users(id),
      created_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
      CHECK(end_at > start_at)
    );
    CREATE INDEX IF NOT EXISTS driver_shifts_driver_time_idx ON driver_shifts(driver_id, start_at DESC);
    CREATE UNIQUE INDEX IF NOT EXISTS driver_shifts_one_open_idx ON driver_shifts(driver_id) WHERE status IN ('scheduled','active');
    CREATE TABLE IF NOT EXISTS messages (
      id BIGSERIAL PRIMARY KEY, sender_id BIGINT NOT NULL REFERENCES users(id),
      recipient_id BIGINT NOT NULL REFERENCES users(id), body TEXT NOT NULL,
      created_at TIMESTAMPTZ NOT NULL DEFAULT NOW(), delivered_at TIMESTAMPTZ, read_at TIMESTAMPTZ
    );
    ALTER TABLE messages ADD COLUMN IF NOT EXISTS delivered_at TIMESTAMPTZ;
    CREATE TABLE IF NOT EXISTS geo_zones (
      id BIGSERIAL PRIMARY KEY, name TEXT NOT NULL, latitude DOUBLE PRECISION NOT NULL,
      longitude DOUBLE PRECISION NOT NULL, radius_m INTEGER NOT NULL CHECK(radius_m BETWEEN 50 AND 50000),
      active BOOLEAN NOT NULL DEFAULT TRUE, created_at TIMESTAMPTZ NOT NULL DEFAULT NOW()
    );
    CREATE TABLE IF NOT EXISTS geofence_events (
      id BIGSERIAL PRIMARY KEY, driver_id BIGINT NOT NULL REFERENCES users(id) ON DELETE CASCADE,
      zone_id BIGINT REFERENCES geo_zones(id) ON DELETE SET NULL, event_type TEXT NOT NULL,
      latitude DOUBLE PRECISION NOT NULL, longitude DOUBLE PRECISION NOT NULL,
      created_at TIMESTAMPTZ NOT NULL DEFAULT NOW()
    );
    CREATE TABLE IF NOT EXISTS delivery_jobs (
      id BIGSERIAL PRIMARY KEY, title TEXT NOT NULL, latitude DOUBLE PRECISION NOT NULL,
      longitude DOUBLE PRECISION NOT NULL, assigned_driver_id BIGINT REFERENCES users(id),
      status TEXT NOT NULL DEFAULT 'assigned' CHECK(status IN ('assigned','completed','cancelled')),
      created_at TIMESTAMPTZ NOT NULL DEFAULT NOW(), completed_at TIMESTAMPTZ
    );
    CREATE INDEX IF NOT EXISTS delivery_jobs_driver_status_idx ON delivery_jobs(assigned_driver_id,status);
    ALTER TABLE delivery_jobs ADD COLUMN IF NOT EXISTS due_at TIMESTAMPTZ;
    CREATE TABLE IF NOT EXISTS shift_requests (
      id BIGSERIAL PRIMARY KEY, driver_id BIGINT NOT NULL REFERENCES users(id) ON DELETE CASCADE,
      requested_start_at TIMESTAMPTZ NOT NULL, requested_end_at TIMESTAMPTZ NOT NULL,
      status TEXT NOT NULL DEFAULT 'pending' CHECK(status IN ('pending','approved','rejected','cancelled')),
      note TEXT, reviewed_by BIGINT REFERENCES users(id), reviewed_at TIMESTAMPTZ,
      created_at TIMESTAMPTZ NOT NULL DEFAULT NOW(), CHECK(requested_end_at>requested_start_at)
    );
    CREATE INDEX IF NOT EXISTS shift_requests_status_time_idx ON shift_requests(status,created_at DESC);
    CREATE TABLE IF NOT EXISTS operational_events (
      id BIGSERIAL PRIMARY KEY, driver_id BIGINT REFERENCES users(id) ON DELETE SET NULL,
      actor_id BIGINT REFERENCES users(id) ON DELETE SET NULL, event_type TEXT NOT NULL,
      severity TEXT NOT NULL DEFAULT 'info', details JSONB NOT NULL DEFAULT '{}'::jsonb,
      created_at TIMESTAMPTZ NOT NULL DEFAULT NOW()
    );
    CREATE INDEX IF NOT EXISTS operational_events_time_idx ON operational_events(created_at DESC);
  `);
  const username = process.env.ADMIN_USERNAME;
  const password = process.env.ADMIN_PASSWORD;
  if (username && password) {
    const hash = await bcrypt.hash(password, 12);
    await pool.query(
      `INSERT INTO users(username,password_hash,full_name,role) VALUES($1,$2,$3,'manager')
       ON CONFLICT(username) DO UPDATE SET
         password_hash=EXCLUDED.password_hash,
         full_name=EXCLUDED.full_name,
         role='manager',
         active=TRUE`,
      [username,hash,process.env.ADMIN_FULL_NAME || "مدير النظام"]
    );
  }
}
const distanceKm = (a,b) => {
  const rad = n => n * Math.PI / 180;
  const dLat=rad(b.latitude-a.latitude), dLon=rad(b.longitude-a.longitude);
  const x=Math.sin(dLat/2)**2 + Math.cos(rad(a.latitude))*Math.cos(rad(b.latitude))*Math.sin(dLon/2)**2;
  return 6371 * 2 * Math.atan2(Math.sqrt(x),Math.sqrt(1-x));
};
app.get("/app/version", (_req,res)=>res.json({
  version: "1.7.19",
  buildNumber: 39,
  downloadUrl: "https://github.com/didsys61-del/TRKE1/releases/download/v1.7.19/app-release.apk",
  forceUpdate: process.env.APP_FORCE_UPDATE === "true",
  releaseNotes: "خريطة كاملة الشاشة للمدير والموظف، تحسين بلاغات الطريق، إصلاحات المكالمات الصوتية، وحفظ خاص لمستندات الموظفين."
}));
app.get("/health", (_req,res)=>res.json({ok:true,service:"TRKE1 API",version:"1.7.19",roadReportsEndpoint:true,trafficIncidentsEndpoint:true}));

async function sendOneSignalPush(externalIds,title,body,data={}) {
  const restKey=process.env.ONESIGNAL_REST_API_KEY;
  if(!restKey || !externalIds.length) return;
  try {
    const response=await fetch("https://api.onesignal.com/notifications",{
      method:"POST",
      headers:{"Content-Type":"application/json","Authorization":"Key "+restKey},
      body:JSON.stringify({
        app_id:process.env.ONESIGNAL_APP_ID || "f1988546-3c4f-45b6-9b0f-a51e9366f713",
        headings:{ar:title,en:title},
        contents:{ar:body,en:body},
        include_aliases:{external_id:externalIds.map(String)},
        target_channel:"push",
        idempotency_key:randomUUID(),
        priority:10,
        ttl:86400,
        data
      })
    });
    if(!response.ok) {
      const detail=await response.text().catch(()=> "");
      console.error("OneSignal message push failed",response.status,detail.slice(0,500));
    }
  } catch(error) {
    console.error("OneSignal message push error",error);
  }
}

const adminBroadcastLimiter = rateLimit({ windowMs: 60 * 1000, limit: 5, standardHeaders: true, legacyHeaders: false });
app.post("/admin/notifications", auth, managerOnly, adminBroadcastLimiter, asyncRoute(async(req,res)=>{
  const type=String(req.body?.type||"warning");
  const title=String(req.body?.title||"").trim().slice(0,100);
  const body=String(req.body?.body||"").trim().slice(0,1500);
  const tone=String(req.body?.tone||"alert");
  if(!["alert","click"].includes(tone)) return res.status(400).json({error:"نغمة التنبيه غير صالحة"});
  if(!["warning","notice","weather"].includes(type)) return res.status(400).json({error:"نوع التنبيه غير صالح"});
  if(!body) return res.status(400).json({error:"اكتب نص التنبيه"});
  const appId=process.env.ONESIGNAL_APP_ID || "f1988546-3c4f-45b6-9b0f-a51e9366f713";
  const restKey=process.env.ONESIGNAL_REST_API_KEY;
  if(!restKey) return res.status(503).json({error:"إرسال الإشعارات غير مفعّل على الخادم بعد. أضف مفتاح OneSignal REST API إلى متغيرات Railway باسم ONESIGNAL_REST_API_KEY."});
  const audience=await pool.query("SELECT id FROM users WHERE role IN ('driver','employee') AND active=TRUE ORDER BY id");
  const externalIds=audience.rows.map(row=>String(row.id));
  if(!externalIds.length) return res.status(409).json({error:"لا يوجد سائقون نشطون لإرسال التنبيه إليهم."});
  if(externalIds.length>20000) return res.status(413).json({error:"عدد السائقين النشطين يتجاوز الحد الأقصى للإرسال دفعة واحدة."});
  const heading=title || (type==="weather"?"تنبيه جوي من الإدارة":type==="notice"?"تنويه من الإدارة":"تحذير إداري مهم");
  const response=await fetch("https://api.onesignal.com/notifications",{
    method:"POST",
    headers:{"Content-Type":"application/json","Authorization":"Key "+restKey},
    body:JSON.stringify({
      app_id:appId,
      headings:{ar:heading,en:heading},
      contents:{ar:body,en:body},
      include_aliases:{external_id:externalIds},
      target_channel:"push",
      idempotency_key:randomUUID(),
      priority:type==="warning"?10:8,
      ttl:86400,
      name:"TRKE1 admin "+type,
      data:{type,source:"admin_broadcast",tone}
    })
  });
  const result=await response.json().catch(()=>({}));
  if(!response.ok){
    console.error("OneSignal broadcast failed",response.status,result.errors||result);
    return res.status(502).json({error:"تعذر إرسال الإشعار عبر OneSignal. تحقق من مفتاح الخدمة وإعدادات FCM."});
  }
  await pool.query(
    "INSERT INTO operational_events(actor_id,event_type,severity,details) VALUES($1,'admin_broadcast',$2,$3)",
    [req.user.id,type==="warning"?"warning":"info",JSON.stringify({type,title:heading,notificationId:result.id||null,recipients:result.recipients??null})]
  );
  res.status(202).json({ok:true,notificationId:result.id||null,recipients:result.recipients??null,type});
}));

app.post("/auth/login", asyncRoute(async(req,res)=>{
  const {username,password}=req.body || {};
  if(!username || !password) return res.status(400).json({error:"أدخل اسم المستخدم وكلمة المرور"});
  const q=await pool.query("SELECT * FROM users WHERE username=$1 AND active=TRUE",[String(username).trim()]);
  const user=q.rows[0];
  if(!user || !(await bcrypt.compare(String(password),user.password_hash))) return res.status(401).json({error:"بيانات الدخول غير صحيحة"});
  const token=jwt.sign({id:user.id,username:user.username,role:user.role,fullName:user.full_name},JWT_SECRET,{expiresIn:"14d"});
  res.json({token,user:{id:user.id,username:user.username,fullName:user.full_name,role:user.role}});
}));
app.get("/me",auth,(req,res)=>res.json({user:req.user}));
app.post("/drivers",auth,managerOnly,asyncRoute(async(req,res)=>{
  const {username,password,fullName}=req.body || {};
  const role=String(req.body?.role||"driver");
  if(!username || !password || !fullName || String(password).length<8 || !["driver","employee"].includes(role)) return res.status(400).json({error:"أدخل الاسم واسم المستخدم وكلمة مرور صالحة وحدد نوع الحساب"});
  const hash=await bcrypt.hash(String(password),12);
  try {
    const q=await pool.query("INSERT INTO users(username,password_hash,full_name,role) VALUES($1,$2,$3,$4) RETURNING id,username,full_name,role,active,created_at",[String(username).trim(),hash,String(fullName).trim(),role]);
    res.status(201).json({driver:q.rows[0]});
  } catch(e) { if(e.code==="23505") return res.status(409).json({error:"اسم المستخدم مستخدم مسبقاً"}); throw e; }
}));
app.get("/drivers",auth,managerOnly,asyncRoute(async(_req,res)=>{
  const q=await pool.query("SELECT id,username,full_name,role,active,created_at FROM users WHERE role IN ('driver','employee') ORDER BY id DESC");
  res.json({drivers:q.rows});
}));
app.patch("/drivers/:id",auth,managerOnly,asyncRoute(async(req,res)=>{
  const active=Boolean(req.body?.active);
  const q=await pool.query("UPDATE users SET active=$1 WHERE id=$2 AND role IN ('driver','employee') RETURNING id,username,full_name,role,active",[active,req.params.id]);
  if(!q.rowCount) return res.status(404).json({error:"السائق غير موجود"});
  res.json({driver:q.rows[0]});
}));
app.get("/drivers/:id/shifts/current",auth,managerOnly,asyncRoute(async(req,res)=>{
  const driver=await pool.query("SELECT id FROM users WHERE id=$1 AND role IN ('driver','employee')",[req.params.id]);
  if(!driver.rowCount) return res.status(404).json({error:"السائق غير موجود"});
  const q=await pool.query("SELECT * FROM driver_shifts WHERE driver_id=$1 AND status IN ('scheduled','active') ORDER BY start_at DESC LIMIT 1",[req.params.id]);
  res.json({shift:q.rows[0]||null});
}));
app.post("/drivers/:id/shifts",auth,managerOnly,asyncRoute(async(req,res)=>{
  const startAt=new Date(req.body?.startAt), endAt=new Date(req.body?.endAt);
  if(!Number.isFinite(startAt.getTime())||!Number.isFinite(endAt.getTime())||endAt<=startAt) return res.status(400).json({error:"حدد وقت بداية ونهاية صحيحين"});
  const client=await pool.connect();
  try {
    await client.query("BEGIN");
    const driver=await client.query("SELECT id FROM users WHERE id=$1 AND role IN ('driver','employee') FOR UPDATE",[req.params.id]);
    if(!driver.rowCount){await client.query("ROLLBACK");return res.status(404).json({error:"السائق غير موجود"});}
    const open=await client.query("SELECT id,started_at FROM driver_shifts WHERE driver_id=$1 AND status IN ('scheduled','active') ORDER BY start_at DESC LIMIT 1 FOR UPDATE",[req.params.id]);
    const now=new Date();
    const status=startAt<=now&&endAt>now?"active":"scheduled";
    let q;
    if(open.rowCount){
      q=await client.query("UPDATE driver_shifts SET start_at=$2::timestamptz,end_at=$3::timestamptz,status=$4::text,started_at=CASE WHEN $4::text='active' THEN COALESCE(started_at,$2::timestamptz) ELSE NULL::timestamptz END,ended_at=NULL WHERE id=$1 RETURNING *",[open.rows[0].id,startAt.toISOString(),endAt.toISOString(),status]);
    } else {
      q=await client.query("INSERT INTO driver_shifts(driver_id,start_at,end_at,status,started_at,created_by) VALUES($1,$2::timestamptz,$3::timestamptz,$4::text,CASE WHEN $4::text='active' THEN $2::timestamptz ELSE NULL::timestamptz END,$5) RETURNING *",[req.params.id,startAt.toISOString(),endAt.toISOString(),status,req.user.id]);
    }
    await client.query("COMMIT");
    res.status(open.rowCount?200:201).json({shift:q.rows[0],updated:open.rowCount>0,timezone:"Asia/Baghdad"});
  } catch(e) {
    await client.query("ROLLBACK");
    throw e;
  } finally {client.release();}
}));
app.get("/shift/current",auth,asyncRoute(async(req,res)=>{
  if(!isFieldRole(req.user.role)) return res.status(403).json({error:"حساب السائق فقط"});
  await pool.query("UPDATE driver_shifts SET status='completed',ended_at=COALESCE(ended_at,NOW()) WHERE driver_id=$1 AND status IN ('scheduled','active') AND end_at<=NOW()",[req.user.id]);
  await pool.query("UPDATE driver_shifts SET status='active',started_at=COALESCE(started_at,start_at) WHERE driver_id=$1 AND status='scheduled' AND start_at<=NOW() AND end_at>NOW()",[req.user.id]);
  const q=await pool.query("SELECT * FROM driver_shifts WHERE driver_id=$1 ORDER BY start_at DESC LIMIT 1",[req.user.id]);
  res.json({shift:q.rows[0]||null});
}));
app.post("/shift/request",auth,asyncRoute(async(req,res)=>{
  if(!isFieldRole(req.user.role)) return res.status(403).json({error:"حساب السائق فقط"});
  const startAt=new Date(req.body?.startAt),endAt=new Date(req.body?.endAt);
  if(!Number.isFinite(startAt.getTime())||!Number.isFinite(endAt.getTime())||endAt<=startAt||endAt-startAt>18*60*60*1000)
    return res.status(400).json({error:"حدد بداية ونهاية صحيحتين لمدة لا تتجاوز 18 ساعة"});
  const active=await pool.query("SELECT id FROM driver_shifts WHERE driver_id=$1 AND status='active' AND end_at>NOW()",[req.user.id]);
  if(active.rowCount) return res.status(409).json({error:"أنهِ دوامك الحالي أولاً"});
  const pending=await pool.query("SELECT id FROM shift_requests WHERE driver_id=$1 AND status='pending'",[req.user.id]);
  if(pending.rowCount) return res.status(409).json({error:"لديك طلب دوام بانتظار موافقة الإدارة"});
  const q=await pool.query("INSERT INTO shift_requests(driver_id,requested_start_at,requested_end_at,note) VALUES($1,$2,$3,$4) RETURNING *",[req.user.id,startAt.toISOString(),endAt.toISOString(),String(req.body?.note||"").slice(0,500)]);
  await pool.query("INSERT INTO operational_events(driver_id,actor_id,event_type,severity,details) VALUES($1,$1,'shift_requested','info',$2)",[req.user.id,JSON.stringify({requestId:q.rows[0].id})]);
  io.to("managers").emit("shift:request",q.rows[0]);
  res.status(201).json({request:q.rows[0]});
}));
app.get("/shift/request",auth,asyncRoute(async(req,res)=>{
  if(req.user.role==="manager"){
    const q=await pool.query("SELECT r.*,u.full_name AS driver_name FROM shift_requests r JOIN users u ON u.id=r.driver_id WHERE r.status='pending' ORDER BY r.created_at ASC");
    return res.json({requests:q.rows});
  }
  const q=await pool.query("SELECT * FROM shift_requests WHERE driver_id=$1 ORDER BY created_at DESC LIMIT 10",[req.user.id]);
  res.json({requests:q.rows});
}));
app.patch("/shift/request/:id",auth,managerOnly,asyncRoute(async(req,res)=>{
  const decision=req.body?.decision;
  if(!["approved","rejected"].includes(decision)) return res.status(400).json({error:"قرار غير صالح"});
  const client=await pool.connect();
  try{
    await client.query("BEGIN");
    const rq=await client.query("SELECT * FROM shift_requests WHERE id=$1 FOR UPDATE",[req.params.id]);
    if(!rq.rowCount||rq.rows[0].status!=="pending"){await client.query("ROLLBACK");return res.status(409).json({error:"الطلب غير موجود أو تمت مراجعته"});}
    const r=rq.rows[0];
    if(decision==="approved"){
      // Serialize approvals per driver before checking the existing open-shift constraint.
      await client.query("SELECT id FROM users WHERE id=$1 FOR UPDATE",[r.driver_id]);
      const open=await client.query("SELECT id FROM driver_shifts WHERE driver_id=$1 AND status IN ('scheduled','active') FOR UPDATE",[r.driver_id]);
      if(open.rowCount){await client.query("ROLLBACK");return res.status(409).json({error:"لدى السائق وردية مجدولة أو نشطة بالفعل"});}
      const now=new Date();
      const status=new Date(r.requested_start_at)<=now&&new Date(r.requested_end_at)>now?"active":"scheduled";
      await client.query("INSERT INTO driver_shifts(driver_id,start_at,end_at,status,started_at,created_by) VALUES($1,$2,$3,$4,CASE WHEN $4='active' THEN $2 ELSE NULL END,$5)",[r.driver_id,r.requested_start_at,r.requested_end_at,status,req.user.id]);
    }
    const updated=await client.query("UPDATE shift_requests SET status=$2,reviewed_by=$3,reviewed_at=NOW() WHERE id=$1 RETURNING *",[r.id,decision,req.user.id]);
    await client.query("INSERT INTO operational_events(driver_id,actor_id,event_type,severity,details) VALUES($1,$2,$3,'info',$4)",[r.driver_id,req.user.id,"shift_"+decision,JSON.stringify({requestId:r.id})]);
    await client.query("COMMIT");
    io.to("user:"+r.driver_id).emit("shift:request-result",updated.rows[0]);
    res.json({request:updated.rows[0]});
  }catch(e){
    await client.query("ROLLBACK");
    if(e.code==="23505")return res.status(409).json({error:"لدى الموظف دوام مجدول بالفعل. حدّث القائمة قبل الموافقة."});
    throw e;
  }finally{client.release();}
}));
app.get("/manager/overview",auth,managerOnly,asyncRoute(async(_req,res)=>{
  const q=await pool.query(`SELECT u.id AS driver_id,u.full_name,
    l.latitude,l.longitude,l.recorded_at AS last_gps_at,
    sh.status AS shift_status,sh.start_at,sh.end_at,
    CASE WHEN l.id IS NULL THEN 'no_gps' WHEN l.recorded_at<NOW()-interval '90 seconds' THEN 'gps_stale' ELSE 'gps_recent' END AS gps_state
    FROM users u LEFT JOIN LATERAL(SELECT * FROM locations WHERE driver_id=u.id ORDER BY recorded_at DESC LIMIT 1) l ON TRUE
    LEFT JOIN LATERAL(SELECT status,start_at,end_at FROM driver_shifts WHERE driver_id=u.id AND status IN ('scheduled','active') ORDER BY start_at DESC LIMIT 1) sh ON TRUE
    WHERE u.role IN ('driver','employee') AND u.active=TRUE ORDER BY u.id`);
  res.json({drivers:q.rows});
}));
app.get("/manager/events",auth,managerOnly,asyncRoute(async(_req,res)=>{
  const q=await pool.query(`SELECT e.*,u.full_name AS driver_name FROM operational_events e LEFT JOIN users u ON u.id=e.driver_id ORDER BY e.created_at DESC LIMIT 200`);
  res.json({events:q.rows});
}));

 let trafficIncidentCache={expiresAt:0,payload:null};
 app.get("/traffic/incidents",auth,asyncRoute(async(_req,res)=>{
  const secret=process.env.TAREKY_SECRET_KEY;
  if(!secret) return res.json({available:false,source:"community_reports",features:[],message:"الموجز الخارجي غير مفعّل؛ البلاغات المجتمعية ما زالت متاحة."});
  if(trafficIncidentCache.payload&&Date.now()<trafficIncidentCache.expiresAt) return res.json(trafficIncidentCache.payload);
  const response=await fetch("https://api.tareky.com/v1/feeds/incidents.geojson",{headers:{Authorization:"Bearer "+secret,Accept:"application/geo+json, application/json"},signal:AbortSignal.timeout(8000)});
  if(!response.ok){
   if(response.status===429){
    const retryAfter=response.headers.get("retry-after");
    const retrySeconds=Number(retryAfter);
    const payload={available:false,source:"tareky",features:[],retryAfter:retryAfter||null};
    trafficIncidentCache={expiresAt:Date.now()+(Number.isFinite(retrySeconds)?Math.max(300000,retrySeconds*1000):300000),payload};
    return res.status(200).json(payload);
   }
   console.error("Tareky incident feed failed",response.status);
   return res.status(502).json({error:"تعذر جلب موجز الحوادث الخارجي"});
  }
  const feed=await response.json();
  const features=Array.isArray(feed?.features)?feed.features.slice(0,500):[];
  const payload={available:true,source:"tareky",features,updatedAt:new Date().toISOString()};
  trafficIncidentCache={expiresAt:Date.now()+300000,payload};
  res.json(payload);
 }));

 // Community road reports reuse operational_events.details (JSONB); no schema changes.
 const roadReportCategories = new Set(["pothole","speed_bump","damaged_road","obstacle","congestion","accident","closed_road"]);
 app.get("/road-reports",auth,asyncRoute(async(_req,res)=>{
   const q=await pool.query(`
     SELECT e.id,e.driver_id,e.details,e.created_at,u.full_name AS driver_name,
       (SELECT COUNT(*)::int FROM operational_events c
        WHERE c.event_type='road_report_confirmed' AND c.details->>'reportId'=e.id::text) AS confirmations
     FROM operational_events e
     LEFT JOIN users u ON u.id=e.driver_id
     WHERE e.event_type='road_report'
       AND e.created_at>NOW()-interval '12 hours'
       AND NOT EXISTS(
         SELECT 1 FROM operational_events x
         WHERE x.event_type='road_report_closed' AND x.details->>'reportId'=e.id::text
       )
     ORDER BY e.created_at DESC LIMIT 200
   `);
   res.json({reports:q.rows});
 }));
 app.post("/road-reports",auth,asyncRoute(async(req,res)=>{
   if(!isFieldRole(req.user.role)) return res.status(403).json({error:"إرسال بلاغات الطريق متاح للموظفين فقط"});
   const category=String(req.body?.category||"");
   const latitude=Number(req.body?.latitude),longitude=Number(req.body?.longitude);
   if(!roadReportCategories.has(category)||!Number.isFinite(latitude)||!Number.isFinite(longitude)||latitude < -90||latitude > 90||longitude < -180||longitude > 180)
     return res.status(400).json({error:"نوع البلاغ أو إحداثياته غير صحيحة"});
   const shift=await pool.query("SELECT id FROM driver_shifts WHERE driver_id=$1 AND status='active' AND start_at<=NOW() AND end_at>NOW() ORDER BY start_at DESC LIMIT 1",[req.user.id]);
   if(!shift.rowCount) return res.status(403).json({error:"يمكن إرسال بلاغ الطريق أثناء الشفت النشط فقط"});
   const details={category,latitude,longitude,description:String(req.body?.description||"").trim().slice(0,240)};
   const q=await pool.query("INSERT INTO operational_events(driver_id,actor_id,event_type,severity,details) VALUES($1,$1,'road_report','warning',$2) RETURNING id,driver_id,details,created_at",[req.user.id,JSON.stringify(details)]);
   const report={...q.rows[0],driver_name:req.user.fullName,confirmations:0};
   io.to("managers").emit("road-report:new",report);
   io.to("drivers").emit("road-report:new",report);
   res.status(201).json({report});
 }));
 app.post("/road-reports/:id/confirm",auth,asyncRoute(async(req,res)=>{
   if(!isFieldRole(req.user.role)) return res.status(403).json({error:"تأكيد البلاغات متاح للموظفين فقط"});
   const report=await pool.query("SELECT id,driver_id FROM operational_events e WHERE id=$1 AND event_type='road_report' AND created_at>NOW()-interval '12 hours' AND NOT EXISTS(SELECT 1 FROM operational_events x WHERE x.event_type='road_report_closed' AND x.details->>'reportId'=e.id::text)",[req.params.id]);
   if(!report.rowCount) return res.status(404).json({error:"البلاغ غير موجود أو انتهت صلاحيته"});
   if(String(report.rows[0].driver_id)===String(req.user.id)) return res.status(409).json({error:"لا يمكنك تأكيد بلاغك بنفسك"});
   const prior=await pool.query("SELECT id FROM operational_events WHERE event_type='road_report_confirmed' AND actor_id=$1 AND details->>'reportId'=$2 LIMIT 1",[req.user.id,String(req.params.id)]);
   if(prior.rowCount) return res.status(409).json({error:"سبق أن أكدت هذا البلاغ"});
   await pool.query("INSERT INTO operational_events(driver_id,actor_id,event_type,severity,details) VALUES($1,$2,'road_report_confirmed','info',$3)",[report.rows[0].driver_id,req.user.id,JSON.stringify({reportId:String(req.params.id)})]);
   const result={reportId:String(req.params.id),driverId:req.user.id};
   io.to("managers").emit("road-report:confirmed",result);
   io.to("drivers").emit("road-report:confirmed",result);
   res.json({ok:true});
 }));
 app.patch("/road-reports/:id/close",auth,managerOnly,asyncRoute(async(req,res)=>{
   const report=await pool.query("SELECT id,driver_id FROM operational_events e WHERE id=$1 AND event_type='road_report' AND NOT EXISTS(SELECT 1 FROM operational_events x WHERE x.event_type='road_report_closed' AND x.details->>'reportId'=e.id::text)",[req.params.id]);
   if(!report.rowCount) return res.status(404).json({error:"البلاغ غير موجود أو تمت مراجعته"});
   await pool.query("INSERT INTO operational_events(driver_id,actor_id,event_type,severity,details) VALUES($1,$2,'road_report_closed','info',$3)",[report.rows[0].driver_id,req.user.id,JSON.stringify({reportId:String(req.params.id),reason:String(req.body?.reason||"reviewed").slice(0,80)})]);
   const result={reportId:String(req.params.id)};
   io.to("managers").emit("road-report:closed",result);
   io.to("drivers").emit("road-report:closed",result);
   res.json({ok:true});
 }));

app.post("/shift/end",auth,asyncRoute(async(req,res)=>{
  if(!isFieldRole(req.user.role)) return res.status(403).json({error:"حساب السائق فقط"});
  const q=await pool.query("UPDATE driver_shifts SET status='completed',ended_at=NOW() WHERE driver_id=$1 AND status='active' RETURNING *",[req.user.id]);
  if(!q.rowCount) return res.status(409).json({error:"لا يوجد شفت جارٍ لإنهائه"});
  io.to("managers").emit("driver:shift-ended",{driverId:req.user.id,endedAt:q.rows[0].ended_at});
  res.json({shift:q.rows[0]});
}));
app.post("/locations",auth,asyncRoute(async(req,res)=>{
  if(!isFieldRole(req.user.role)) return res.status(403).json({error:"حساب السائق فقط"});
  const {latitude,longitude,accuracy,speed,heading,recordedAt:clientRecordedAt,clientSequence}=req.body || {};
  if(!Number.isFinite(latitude)||!Number.isFinite(longitude)||latitude < -90||latitude > 90||longitude < -180||longitude > 180) return res.status(400).json({error:"إحداثيات غير صحيحة"});
  const parsedRecordedAt=clientRecordedAt?new Date(clientRecordedAt):new Date();
  if(!Number.isFinite(parsedRecordedAt.getTime())||parsedRecordedAt.getTime()>Date.now()+120000) return res.status(400).json({error:"وقت تسجيل الموقع غير صحيح"});
  await pool.query("UPDATE driver_shifts SET status='completed',ended_at=COALESCE(ended_at,NOW()) WHERE driver_id=$1 AND status IN ('scheduled','active') AND end_at<=NOW()",[req.user.id]);
  await pool.query("UPDATE driver_shifts SET status='active',started_at=COALESCE(started_at,start_at) WHERE driver_id=$1 AND status='scheduled' AND start_at<=NOW() AND end_at>NOW()",[req.user.id]);
  const shift=await pool.query("SELECT id,start_at,end_at FROM driver_shifts WHERE driver_id=$1 AND status IN ('active','completed') AND start_at<=$2 AND end_at>=$2 ORDER BY start_at DESC LIMIT 1",[req.user.id,parsedRecordedAt.toISOString()]);
  if(!shift.rowCount) return res.status(403).json({error:"لا يمكنك إرسال موقعك خارج وقت الشفت المحدد من الإدارة"});
  if(parsedRecordedAt<new Date(shift.rows[0].start_at)||parsedRecordedAt>new Date(shift.rows[0].end_at)) return res.status(403).json({error:"نقطة الموقع لا تقع ضمن وقت الشفت الحالي"});
  const existing=await pool.query("SELECT id,recorded_at FROM locations WHERE driver_id=$1 AND recorded_at=$2 AND latitude=$3 AND longitude=$4 LIMIT 1",[req.user.id,parsedRecordedAt.toISOString(),latitude,longitude]);
  const q=existing.rowCount?existing:await pool.query("INSERT INTO locations(driver_id,latitude,longitude,accuracy,speed_kmh,heading,recorded_at) VALUES($1,$2,$3,$4,$5,$6,$7) RETURNING id,recorded_at",[req.user.id,latitude,longitude,Number.isFinite(accuracy)?accuracy:null,Number.isFinite(speed)?speed:null,Number.isFinite(heading)?heading:null,parsedRecordedAt.toISOString()]);
  const point={driverId:req.user.id,fullName:req.user.fullName,latitude,longitude,accuracy,speed:Number.isFinite(speed)?speed:null,heading:Number.isFinite(heading)?heading:null,clientSequence:Number.isSafeInteger(clientSequence)?clientSequence:null,recordedAt:q.rows[0].recorded_at,receivedAt:new Date().toISOString(),duplicate:Boolean(existing.rowCount)};
  const lateJobs=await pool.query(`SELECT id,title,due_at FROM delivery_jobs WHERE assigned_driver_id=$1 AND status='assigned' AND due_at IS NOT NULL AND due_at<NOW() AND NOT EXISTS(SELECT 1 FROM operational_events e WHERE e.event_type='delivery_late' AND e.details->>'jobId'=delivery_jobs.id::text)`,[req.user.id]);
  for(const job of lateJobs.rows){
    const event=await pool.query("INSERT INTO operational_events(driver_id,event_type,severity,details) VALUES($1,'delivery_late','warning',$2) RETURNING *",[req.user.id,JSON.stringify({jobId:job.id,title:job.title,dueAt:job.due_at})]);
    io.to("managers").emit("delivery:late",{driverId:req.user.id,fullName:req.user.fullName,job,event:event.rows[0]});
  }
  const zones=await pool.query("SELECT * FROM geo_zones WHERE active=TRUE");
  if(zones.rowCount){
   const insideNow=zones.rows.some(z=>distanceKm({latitude,longitude},{latitude:Number(z.latitude),longitude:Number(z.longitude)})*1000<=Number(z.radius_m));
   const previous=await pool.query("SELECT latitude,longitude FROM locations WHERE driver_id=$1 AND id<>$2 ORDER BY recorded_at DESC LIMIT 1",[req.user.id,q.rows[0].id]);
   const wasInside=previous.rowCount&&zones.rows.some(z=>distanceKm(previous.rows[0],{latitude:Number(z.latitude),longitude:Number(z.longitude)})*1000<=Number(z.radius_m));
   if(wasInside&&!insideNow){
    await pool.query("INSERT INTO geofence_events(driver_id,zone_id,event_type,latitude,longitude) VALUES($1,NULL,'outside',$2,$3)",[req.user.id,latitude,longitude]);
    io.to("managers").emit("geofence:alert",{driverId:req.user.id,fullName:req.user.fullName,latitude,longitude,recordedAt:point.recordedAt});
   }
  }
  io.to("managers").emit("driver:location",point);
  res.status(existing.rowCount?200:201).json({location:point,duplicate:Boolean(existing.rowCount)});
}));
app.get("/locations/latest",auth,managerOnly,asyncRoute(async(_req,res)=>{
  const q=await pool.query(`SELECT DISTINCT ON (u.id) u.id AS driver_id,u.full_name,u.role,l.latitude,l.longitude,l.accuracy,l.speed_kmh,l.heading,l.recorded_at
    FROM users u LEFT JOIN locations l ON l.driver_id=u.id
    WHERE u.role IN ('driver','employee') AND u.active=TRUE ORDER BY u.id,l.recorded_at DESC`);
  res.json({locations:q.rows});
}));
app.get("/drivers/:id/distance-today",auth,managerOnly,asyncRoute(async(req,res)=>{
  const q=await pool.query(`SELECT latitude,longitude,recorded_at FROM locations
    WHERE driver_id=$1 AND recorded_at >= date_trunc('day',now()) AND recorded_at < date_trunc('day',now()) + interval '1 day'
    ORDER BY recorded_at ASC`,[req.params.id]);
  let km=0; for(let i=1;i<q.rows.length;i++) km+=distanceKm(q.rows[i-1],q.rows[i]);
  res.json({driverId:Number(req.params.id),points:q.rows.length,distanceKm:Number(km.toFixed(3)),date:new Date().toISOString().slice(0,10)});
}));
app.get("/drivers/:id/route-history",auth,managerOnly,asyncRoute(async(req,res)=>{
  const date=String(req.query.date||new Date().toLocaleDateString("en-CA",{timeZone:"Asia/Baghdad"}));
  if(!/^\d{4}-\d{2}-\d{2}$/.test(date)) return res.status(400).json({error:"تاريخ المسار غير صحيح"});
  const start=new Date(date+"T00:00:00+03:00"),end=new Date(start.getTime()+86400000);
  if(!Number.isFinite(start.getTime())) return res.status(400).json({error:"تاريخ المسار غير صحيح"});
  const driver=await pool.query("SELECT id,full_name,username FROM users WHERE id=$1 AND role IN ('driver','employee')",[req.params.id]);
  if(!driver.rowCount) return res.status(404).json({error:"السائق غير موجود"});
  const points=await pool.query("SELECT latitude,longitude,accuracy,speed_kmh,heading,recorded_at FROM locations WHERE driver_id=$1 AND recorded_at >= $2 AND recorded_at < $3 ORDER BY recorded_at ASC LIMIT 20000",[req.params.id,start.toISOString(),end.toISOString()]);
  res.json({date,driver:driver.rows[0],points:points.rows,count:points.rowCount});
}));

app.get("/drivers/:id/daily-report",auth,managerOnly,asyncRoute(async(req,res)=>{
  const date=String(req.query.date||new Date().toISOString().slice(0,10));
  if(!/^\d{4}-\d{2}-\d{2}$/.test(date)) return res.status(400).json({error:"تاريخ التقرير غير صحيح"});
  const start=new Date(date+"T00:00:00+03:00"), end=new Date(start.getTime()+86400000);
  if(!Number.isFinite(start.getTime())) return res.status(400).json({error:"تاريخ التقرير غير صحيح"});
  const driver=await pool.query("SELECT id,full_name,username,active FROM users WHERE id=$1 AND role IN ('driver','employee')",[req.params.id]);
  if(!driver.rowCount) return res.status(404).json({error:"السائق غير موجود"});
  const [points,shifts]=await Promise.all([
    pool.query("SELECT latitude,longitude,accuracy,speed_kmh,heading,recorded_at FROM locations WHERE driver_id=$1 AND recorded_at >= $2 AND recorded_at < $3 ORDER BY recorded_at ASC",[req.params.id,start.toISOString(),end.toISOString()]),
    pool.query("SELECT start_at,end_at,started_at,ended_at,status FROM driver_shifts WHERE driver_id=$1 AND start_at < $3 AND end_at > $2 ORDER BY start_at ASC",[req.params.id,start.toISOString(),end.toISOString()])
  ]);
  const rows=points.rows; let km=0,stops=0,stopMs=0,clusterMs=0,clusterStart=null,prev=null;
  const flush=()=>{if(clusterMs>=5*60*1000){stops++;stopMs+=clusterMs;}clusterMs=0;clusterStart=null;};
  for(const point of rows){
    const at=new Date(point.recorded_at);
    if(prev){
      const delta=at.getTime()-new Date(prev.recorded_at).getTime();
      const d=distanceKm(prev,point); km+=d;
      if(delta>0&&delta<=90000&&d<=0.05){if(clusterStart===null)clusterStart=new Date(prev.recorded_at);clusterMs+=delta;}
      else flush();
    }
    prev=point;
  }
  flush();
  let shiftMs=0,firstStart=null,lastEnd=null;
  for(const sh of shifts.rows){
    const a=new Date(sh.started_at||sh.start_at), z=new Date(sh.ended_at||sh.end_at);
    const x=Math.max(start.getTime(),a.getTime()), y=Math.min(end.getTime(),z.getTime());
    if(y>x)shiftMs+=y-x;
    if(firstStart===null||a<firstStart)firstStart=a;
    if(lastEnd===null||z>lastEnd)lastEnd=z;
  }
  const last=rows.length?rows[rows.length-1]:null;
  res.json({date,driver:driver.rows[0],distanceKm:Number(km.toFixed(2)),points:rows.length,stopCount:stops,stopMinutes:Math.round(stopMs/60000),shiftMinutes:Math.round(shiftMs/60000),shiftCount:shifts.rowCount,firstLocationAt:rows[0]?.recorded_at||null,lastLocationAt:last?.recorded_at||null,lastLocation:last?{latitude:last.latitude,longitude:last.longitude}:null,shiftStart:firstStart,shiftEnd:lastEnd,stopDetection:"تقديري: توقف محسوب عند ثبات الموقع لمدة 5 دقائق على الأقل مع استمرار وصول GPS"});
}));

 // Chat media: uploads use the Railway S3-compatible object bucket.
 // Uploaded objects are private; the backend returns a time-limited signed read URL.
 app.post("/media/presign",auth,asyncRoute(async(req,res)=>{
   if(!mediaStore) return res.status(503).json({error:"تخزين الوسائط غير مهيأ على الخادم"});
   const {fileName,contentType,size}=req.body||{};
   const allowed=new Set(["image/jpeg","image/png","image/webp","audio/mp4","audio/aac","audio/mpeg","audio/ogg","audio/wav"]);
   const bytes=Number(size);
   if(!allowed.has(String(contentType)) || !Number.isFinite(bytes) || bytes<1 || bytes>15*1024*1024)
     return res.status(400).json({error:"نوع الملف أو حجمه غير مسموح (الحد 15 ميغابايت)"});
   const ext=(String(fileName||"").split(".").pop()||"bin").toLowerCase().replace(/[^a-z0-9]/g,"").slice(0,8)||"bin";
   const key=`messages/${req.user.id}/${Date.now()}-${randomUUID()}.${ext}`;
   const putCommand=new PutObjectCommand({Bucket:mediaBucket,Key:key,ContentType:contentType});
   const uploadUrl=await getSignedUrl(mediaStore,putCommand,{expiresIn:300});
   const getCommand=new GetObjectCommand({Bucket:mediaBucket,Key:key});
   const readUrl=await getSignedUrl(mediaStore,getCommand,{expiresIn:604800});
   res.json({uploadUrl,publicUrl:readUrl,key,expiresIn:300,readUrlExpiresIn:604800});
 }));

 // Private employee identity documents: manager-only API, private S3 objects, no database/schema changes.
 const employeeDocumentSlots = new Set(["national_front","national_back","residence_front","residence_back"]);
 const employeeDocumentKey = (driverId,slot) => `employee-documents/${createHmac("sha256",JWT_SECRET).update(`${driverId}:${slot}`).digest("hex")}`;
 app.get("/manager/drivers/:id/documents",auth,managerOnly,asyncRoute(async(req,res)=>{
   if(!mediaStore) return res.status(503).json({error:"تخزين المستندات غير مهيأ على الخادم"});
   const driverId=String(req.params.id||"");
   if(!/^\d+$/.test(driverId)) return res.status(400).json({error:"رقم الموظف غير صالح"});
   const driver=await pool.query("SELECT id,full_name FROM users WHERE id=$1 AND role IN ('driver','employee')",[driverId]);
   if(!driver.rowCount) return res.status(404).json({error:"الموظف غير موجود"});
   const documents={};
   await Promise.all([...employeeDocumentSlots].map(async(slot)=>{
     try{
       const key=employeeDocumentKey(driverId,slot);
       const head=await mediaStore.send(new HeadObjectCommand({Bucket:mediaBucket,Key:key}));
       documents[slot]={url:`/manager/drivers/${driverId}/documents/${slot}/image`,contentType:head.ContentType||"image/jpeg"};
     }catch(error){
       if(error?.$metadata?.httpStatusCode!==404 && error?.name!=="NotFound") throw error;
       documents[slot]=null;
     }
   }));
   res.json({driver:driver.rows[0],documents});
 }));
 app.get("/manager/drivers/:id/documents/:slot/image",auth,managerOnly,asyncRoute(async(req,res)=>{
   if(!mediaStore) return res.status(503).json({error:"تخزين المستندات غير مهيأ على الخادم"});
   const driverId=String(req.params.id||""),slot=String(req.params.slot||"");
   if(!/^\d+$/.test(driverId)||!employeeDocumentSlots.has(slot)) return res.status(400).json({error:"بيانات المستند غير صالحة"});
   const driver=await pool.query("SELECT id FROM users WHERE id=$1 AND role IN ('driver','employee')",[driverId]);
   if(!driver.rowCount) return res.status(404).json({error:"الموظف غير موجود"});
   const object=await mediaStore.send(new GetObjectCommand({Bucket:mediaBucket,Key:employeeDocumentKey(driverId,slot)}));
   res.setHeader("Content-Type",object.ContentType||"application/octet-stream");
   res.setHeader("Cache-Control","private, no-store, max-age=0");
   if(object.ContentLength!=null) res.setHeader("Content-Length",String(object.ContentLength));
   if(!object.Body||typeof object.Body.pipe!=="function") return res.status(502).json({error:"تعذر قراءة صورة المستند"});
   object.Body.on("error",error=>{console.error("private employee document stream failed",error);if(!res.headersSent)res.status(502);res.end();});
   object.Body.pipe(res);
 }));
 app.post("/manager/drivers/:id/documents/presign",auth,managerOnly,asyncRoute(async(req,res)=>{
   if(!mediaStore) return res.status(503).json({error:"تخزين المستندات غير مهيأ على الخادم"});
   const driverId=String(req.params.id||""),slot=String(req.body?.slot||""),contentType=String(req.body?.contentType||"");
   const size=Number(req.body?.size);
   if(!/^\d+$/.test(driverId) || !employeeDocumentSlots.has(slot)) return res.status(400).json({error:"بيانات المستند غير صالحة"});
   if(!["image/jpeg","image/png","image/webp"].includes(contentType) || !Number.isFinite(size) || size<1 || size>10*1024*1024)
     return res.status(400).json({error:"يسمح بصور JPG أو PNG أو WEBP حتى 10 ميغابايت"});
   const driver=await pool.query("SELECT id FROM users WHERE id=$1 AND role IN ('driver','employee')",[driverId]);
   if(!driver.rowCount) return res.status(404).json({error:"الموظف غير موجود"});
   const key=employeeDocumentKey(driverId,slot);
   const uploadUrl=await getSignedUrl(mediaStore,new PutObjectCommand({Bucket:mediaBucket,Key:key,ContentType:contentType}),{expiresIn:300});
   res.json({uploadUrl,expiresIn:300});
 }));
 app.get("/calls/ice",auth,asyncRoute(async(_req,res)=>{
 const stunServers=[
  {urls:["stun:stun.cloudflare.com:3478","stun:stun.cloudflare.com:443"]},
  {urls:["stun:stun.l.google.com:19302"]}
 ];
 if(process.env.TURN_KEY_ID && process.env.TURN_KEY_API_TOKEN){
  try{
   const response=await fetch("https://rtc.live.cloudflare.com/v1/turn/keys/"+encodeURIComponent(process.env.TURN_KEY_ID)+"/credentials/generate-ice-servers",{
    method:"POST",
    headers:{Authorization:"Bearer "+process.env.TURN_KEY_API_TOKEN,"Content-Type":"application/json"},
    body:JSON.stringify({ttl:86400}),
    signal:AbortSignal.timeout(8000)
   });
   if(response.ok){
    const result=await response.json();
    if(Array.isArray(result.iceServers)&&result.iceServers.length)
     return res.json({...result,turnConfigured:true});
   }
   console.error("Cloudflare TURN credentials unavailable; using STUN fallback. HTTP",response.status);
  }catch(error){console.error("Cloudflare TURN request failed; using STUN fallback:",error.message);}
 }
 const urls=(process.env.TURN_URLS||"").split(",").map(v=>v.trim()).filter(Boolean);
 if(urls.length&&process.env.TURN_USERNAME&&process.env.TURN_CREDENTIAL)
  return res.json({iceServers:[...stunServers,{urls,username:process.env.TURN_USERNAME,credential:process.env.TURN_CREDENTIAL}],turnConfigured:true});
 return res.json({iceServers:stunServers,turnConfigured:false});
}));

app.post("/messages",auth,asyncRoute(async(req,res)=>{
  let {recipientId,body}=req.body || {};
  if(!body || String(body).trim().length>2000) return res.status(400).json({error:"رسالة أو مستلم غير صالح"});
  if(isFieldRole(req.user.role) && !recipientId) {
    const manager=await pool.query("SELECT id FROM users WHERE role='manager' AND active=TRUE ORDER BY id LIMIT 1");
    recipientId=manager.rows[0]?.id;
  }
  if(!recipientId) return res.status(404).json({error:"لم يتم العثور على حساب الإدارة"});
  const recipient=await pool.query("SELECT id,role FROM users WHERE id=$1 AND active=TRUE",[recipientId]);
  if(!recipient.rowCount) return res.status(404).json({error:"المستلم غير موجود"});
  if(String(recipientId)===String(req.user.id)) return res.status(400).json({error:"لا يمكنك مراسلة حسابك"});
  if(!["manager","driver","employee"].includes(recipient.rows[0].role)) return res.status(403).json({error:"نوع الحساب غير مسموح بالمراسلة"});
  if(req.user.role==="manager" && !isFieldRole(recipient.rows[0].role)) return res.status(403).json({error:"يمكن للإدارة مراسلة حسابات الموظفين فقط"});
  const q=await pool.query("INSERT INTO messages(sender_id,recipient_id,body) VALUES($1,$2,$3) RETURNING *",[req.user.id,recipientId,String(body).trim()]);
  io.to(recipient.rows[0].role==="manager"?"managers":`user:${recipientId}`).emit("message:new",q.rows[0]);
  const pushBody=String(body).startsWith("media:")?"أرسل مرفقاً جديداً":String(body).trim().slice(0,160);
  void sendOneSignalPush([recipientId],"رسالة جديدة في TRKE1",pushBody,{type:"chat_message",senderId:String(req.user.id)});
  res.status(201).json({message:q.rows[0]});
}));
app.get("/messages",auth,asyncRoute(async(req,res)=>{
  const otherId=req.query.with;
  let sql="SELECT m.*,s.full_name AS sender_name,r.full_name AS recipient_name FROM messages m JOIN users s ON s.id=m.sender_id JOIN users r ON r.id=m.recipient_id WHERE (m.sender_id=$1 OR m.recipient_id=$1)";
  const params=[req.user.id];
  if(otherId) {
    const other=await pool.query("SELECT id,role FROM users WHERE id=$1 AND active=TRUE",[otherId]);
    if(!other.rowCount || String(otherId)===String(req.user.id)) return res.status(404).json({error:"المحادثة غير موجودة"});
    if(req.user.role==="manager" && !isFieldRole(other.rows[0].role)) return res.status(403).json({error:"لا يمكن فتح هذه المحادثة"});
    params.push(otherId);
    sql+=" AND ((m.sender_id=$1 AND m.recipient_id=$2) OR (m.sender_id=$2 AND m.recipient_id=$1))";
  } else if(isFieldRole(req.user.role)) {
    sql+=" AND ((m.sender_id=$1 AND r.role='manager') OR (m.recipient_id=$1 AND s.role='manager'))";
  }
  sql+=" ORDER BY m.created_at ASC LIMIT 200";
  const q=await pool.query(sql,params);
  res.json({messages:q.rows});
}));
app.get("/messages/contacts",auth,asyncRoute(async(req,res)=>{
  const q=await pool.query(
    req.user.role==="manager"
      ? `SELECT u.id,u.full_name,u.role,
          (SELECT COUNT(*)::int FROM messages m WHERE m.sender_id=u.id AND m.recipient_id=$1 AND m.read_at IS NULL) AS unread_count,
          (SELECT m.body FROM messages m WHERE (m.sender_id=u.id AND m.recipient_id=$1) OR (m.sender_id=$1 AND m.recipient_id=u.id) ORDER BY m.created_at DESC LIMIT 1) AS last_message
         FROM users u WHERE u.role IN ('driver','employee') AND u.active=TRUE ORDER BY u.full_name`
      : `SELECT u.id,u.full_name,u.role,
          (SELECT COUNT(*)::int FROM messages m WHERE m.sender_id=u.id AND m.recipient_id=$1 AND m.read_at IS NULL) AS unread_count,
          (SELECT m.body FROM messages m WHERE (m.sender_id=u.id AND m.recipient_id=$1) OR (m.sender_id=$1 AND m.recipient_id=u.id) ORDER BY m.created_at DESC LIMIT 1) AS last_message
         FROM users u WHERE u.active=TRUE AND u.id<>$1 AND u.role IN ('manager','driver','employee')
         ORDER BY CASE WHEN u.role='manager' THEN 0 ELSE 1 END,u.full_name`,
    [req.user.id]
  );
  res.json({contacts:q.rows});
}));
app.patch("/messages/delivered",auth,asyncRoute(async(req,res)=>{
  const ids=Array.isArray(req.body?.ids)?req.body.ids.map(v=>String(v)).filter(v=>/^\d+$/.test(v)).slice(0,200):[];
  if(!ids.length) return res.json({ok:true,updated:0});
  const q=await pool.query("UPDATE messages SET delivered_at=COALESCE(delivered_at,NOW()) WHERE recipient_id=$1 AND id=ANY($2::bigint[]) AND delivered_at IS NULL RETURNING id,sender_id,delivered_at",[req.user.id,ids]);
  for(const row of q.rows) io.to(`user:${row.sender_id}`).emit("message:delivered",{messageId:row.id,deliveredAt:row.delivered_at});
  res.json({ok:true,updated:q.rowCount});
}));
app.patch("/messages/read",auth,asyncRoute(async(req,res)=>{
  const senderId=req.body?.senderId;
  if(senderId) await pool.query("UPDATE messages SET read_at=NOW() WHERE recipient_id=$1 AND sender_id=$2 AND read_at IS NULL",[req.user.id,senderId]);
  else await pool.query("UPDATE messages SET read_at=NOW() WHERE recipient_id=$1 AND read_at IS NULL",[req.user.id]);
  res.json({ok:true});
}));
io.use((socket,next)=>{
  try { socket.user=jwt.verify(socket.handshake.auth?.token,JWT_SECRET); next(); }
  catch { next(new Error("unauthorized")); }
});
io.on("connection",socket=>{
  if(socket.user.role==="manager") socket.join("managers");
  if(isFieldRole(socket.user.role)) socket.join("drivers");
  socket.join(`user:${socket.user.id}`);
});
io.on("connection",socket=>{

  const allowedCallPeer=async(peerId)=>{
    if(!/^\d+$/.test(String(peerId||"")) || String(peerId)===String(socket.user.id)) return false;
    const peer=await pool.query("SELECT id,role,active FROM users WHERE id=$1",[peerId]);
    if(!peer.rowCount || !peer.rows[0].active) return false;
    if(socket.user.role==="manager") return isFieldRole(peer.rows[0].role);
    return ["manager","driver","employee"].includes(peer.rows[0].role);
  };
  for(const eventName of ["call:offer","call:answer","call:ice","call:end"]){
    socket.on(eventName,async(payload={})=>{
      try{
        const peerId=payload.recipientId;
        if(!await allowedCallPeer(peerId)) return;
        const safePayload={...payload,senderId:socket.user.id,senderName:socket.user.fullName||"مستخدم"};
        delete safePayload.token;
        io.to("user:"+peerId).emit(eventName,safePayload);
      }catch(error){console.error("call signaling error",error);}
    });
  }
  socket.on("chat:typing",(payload={})=>{
    const typing=payload.typing===true;
    const recipient=String(payload.recipientId||"");
    const event={userId:socket.user.id,fullName:socket.user.fullName||(socket.user.role==="manager"?"الإدارة":"الموظف"),typing};
    if(/^\d+$/.test(recipient) && recipient!==String(socket.user.id)){
      io.to("user:"+recipient).emit("chat:typing",event);
    }else if(isFieldRole(socket.user.role)){
      io.to("managers").emit("chat:typing",event);
    }
  });
});

// Smart driver performance: transparent operational indicators derived from existing GPS and shift records.
app.get("/analytics/performance",auth,managerOnly,asyncRoute(async(_req,res)=>{
 const users=await pool.query("SELECT id,full_name,active FROM users WHERE role IN ('driver','employee') ORDER BY id");
 const drivers=await Promise.all(users.rows.map(async u=>{
  const [points,shifts,locations]=await Promise.all([
   pool.query("SELECT COUNT(*)::int AS count FROM locations WHERE driver_id=$1 AND recorded_at>=date_trunc('day',NOW())",[u.id]),
   pool.query("SELECT COALESCE(SUM(EXTRACT(EPOCH FROM (LEAST(COALESCE(ended_at,end_at),NOW())-GREATEST(start_at,date_trunc('day',NOW()))))/60),0) AS minutes FROM driver_shifts WHERE driver_id=$1 AND start_at<date_trunc('day',NOW())+interval '1 day' AND COALESCE(ended_at,end_at)>date_trunc('day',NOW())",[u.id]),
   pool.query("SELECT latitude,longitude FROM locations WHERE driver_id=$1 AND recorded_at>=date_trunc('day',NOW()) ORDER BY recorded_at ASC",[u.id])
  ]);
  let km=0;for(let i=1;i<locations.rows.length;i++)km+=distanceKm(locations.rows[i-1],locations.rows[i]);
  const gpsPoints=Number(points.rows[0].count||0),minutes=Number(shifts.rows[0].minutes||0);
  const distanceScore=Math.min(100,km/20*100),trackingScore=Math.min(100,gpsPoints/60*100),attendanceScore=Math.min(100,minutes/480*100);
  const score=Math.round(distanceScore*.35+trackingScore*.30+attendanceScore*.35);
  const jobs=await pool.query("SELECT COUNT(*)::int AS count FROM delivery_jobs WHERE assigned_driver_id=$1 AND status='assigned'",[u.id]);
  return {...u,gps_points:gpsPoints,shift_minutes:Math.round(minutes),distance_km:Number(km.toFixed(2)),open_jobs:Number(jobs.rows[0].count||0),score,grade:score>=85?"ممتاز":score>=70?"جيد جداً":score>=50?"جيد":"يحتاج متابعة"};
 }));
 res.json({drivers,method:"تقييم تشغيلي يومي: المسافة 35%، انتظام GPS 30%، مدة الدوام 35%. لا يُعد حكماً على جودة القيادة."});
}));
app.get("/zones",auth,managerOnly,asyncRoute(async(_req,res)=>{
 const q=await pool.query("SELECT * FROM geo_zones ORDER BY id DESC");
 res.json({zones:q.rows});
}));
app.post("/zones",auth,managerOnly,asyncRoute(async(req,res)=>{
 const {name,latitude,longitude,radiusM}=req.body||{};
 if(!String(name||"").trim()||!Number.isFinite(latitude)||!Number.isFinite(longitude)||!Number.isInteger(radiusM)||radiusM<50||radiusM>50000)
  return res.status(400).json({error:"أدخل اسم المنطقة وإحداثيات صحيحة ونطاقاً بين 50 و50000 متر"});
 const q=await pool.query("INSERT INTO geo_zones(name,latitude,longitude,radius_m) VALUES($1,$2,$3,$4) RETURNING *",[String(name).trim(),latitude,longitude,radiusM]);
 res.status(201).json({zone:q.rows[0]});
}));
app.patch("/zones/:id",auth,managerOnly,asyncRoute(async(req,res)=>{
 const active=Boolean(req.body?.active);
 const q=await pool.query("UPDATE geo_zones SET active=$1 WHERE id=$2 RETURNING *",[active,req.params.id]);
 if(!q.rowCount)return res.status(404).json({error:"المنطقة غير موجودة"});
 res.json({zone:q.rows[0]});
}));
app.get("/geofence/events",auth,managerOnly,asyncRoute(async(_req,res)=>{
 const q=await pool.query(`SELECT e.*,u.full_name,z.name AS zone_name FROM geofence_events e
  JOIN users u ON u.id=e.driver_id LEFT JOIN geo_zones z ON z.id=e.zone_id
  ORDER BY e.created_at DESC LIMIT 100`);
 res.json({events:q.rows});
}));
app.get("/dispatch/recommend",auth,managerOnly,asyncRoute(async(req,res)=>{
 const lat=Number(req.query.latitude),lng=Number(req.query.longitude);
 if(!Number.isFinite(lat)||!Number.isFinite(lng)||lat < -90||lat>90||lng < -180||lng>180)
  return res.status(400).json({error:"أدخل إحداثيات موقع الطلب"});
 const q=await pool.query(`SELECT u.id,u.full_name,l.latitude,l.longitude,l.recorded_at,
  (SELECT COUNT(*)::int FROM delivery_jobs j WHERE j.assigned_driver_id=u.id AND j.status='assigned') AS open_jobs
  FROM users u JOIN LATERAL (SELECT latitude,longitude,recorded_at FROM locations WHERE driver_id=u.id ORDER BY recorded_at DESC LIMIT 1) l ON TRUE
  WHERE u.role IN ('driver','employee') AND u.active=TRUE AND l.recorded_at>NOW()-interval '3 minutes'
  AND EXISTS(SELECT 1 FROM driver_shifts sh WHERE sh.driver_id=u.id AND sh.status='active' AND sh.start_at<=NOW() AND sh.end_at>NOW())`);
 const rows=q.rows.map(d=>({...d,distance_km:Number(distanceKm({latitude:lat,longitude:lng},{latitude:Number(d.latitude),longitude:Number(d.longitude)}).toFixed(2))}));
 rows.sort((a,b)=>(a.distance_km+a.open_jobs*2)-(b.distance_km+b.open_jobs*2));
 res.json({drivers:rows.map((d,i)=>({...d,recommendation_score:Math.max(0,Math.round(100-(d.distance_km*2+d.open_jobs*10))),rank:i+1})),rule:"الأقرب أولاً مع تخفيض الأفضلية بمقدار الحمل الحالي. يشترط حساب نشط وشفت جارٍ وموقع حديث خلال 3 دقائق."});
}));
app.get("/dispatch/jobs",auth,managerOnly,asyncRoute(async(_req,res)=>{
 const q=await pool.query(`SELECT j.*,u.full_name AS driver_name FROM delivery_jobs j LEFT JOIN users u ON u.id=j.assigned_driver_id ORDER BY j.created_at DESC LIMIT 100`);
 res.json({jobs:q.rows});
}));
app.patch("/dispatch/jobs/:id/complete",auth,managerOnly,asyncRoute(async(req,res)=>{
 const q=await pool.query("UPDATE delivery_jobs SET status='completed',completed_at=NOW() WHERE id=$1 AND status='assigned' RETURNING *",[req.params.id]);
 if(!q.rowCount)return res.status(404).json({error:"الطلب غير موجود أو مكتمل مسبقاً"});
 res.json({job:q.rows[0]});
}));
app.patch("/dispatch/jobs/:id/deadline",auth,managerOnly,asyncRoute(async(req,res)=>{
  const dueAt=req.body?.dueAt?new Date(req.body.dueAt):null;
  if(req.body?.dueAt&&(!Number.isFinite(dueAt.getTime()))) return res.status(400).json({error:"موعد التسليم غير صالح"});
  const q=await pool.query("UPDATE delivery_jobs SET due_at=$1 WHERE id=$2 AND status='assigned' RETURNING *",[dueAt?dueAt.toISOString():null,req.params.id]);
  if(!q.rowCount)return res.status(404).json({error:"الطلب غير موجود أو مكتمل"});
  res.json({job:q.rows[0]});
}));
app.get("/dispatch/jobs/driver",auth,asyncRoute(async(req,res)=>{
  if(!isFieldRole(req.user.role))return res.status(403).json({error:"حساب السائق فقط"});
  const q=await pool.query("SELECT * FROM delivery_jobs WHERE assigned_driver_id=$1 AND status='assigned' ORDER BY due_at NULLS LAST,created_at",[req.user.id]);
  res.json({jobs:q.rows});
}));
app.post("/dispatch/jobs",auth,managerOnly,asyncRoute(async(req,res)=>{
 const {title,latitude,longitude,driverId,dueAt}=req.body||{};
 if(!String(title||"").trim()||!Number.isFinite(latitude)||!Number.isFinite(longitude)||!driverId)
  return res.status(400).json({error:"بيانات الطلب أو السائق غير مكتملة"});
 const driver=await pool.query(`SELECT u.id FROM users u WHERE u.id=$1 AND u.role IN ('driver','employee') AND u.active=TRUE
  AND EXISTS(SELECT 1 FROM driver_shifts sh WHERE sh.driver_id=u.id AND sh.status='active' AND sh.start_at<=NOW() AND sh.end_at>NOW())
  AND EXISTS(SELECT 1 FROM locations l WHERE l.driver_id=u.id AND l.recorded_at>NOW()-interval '3 minutes')`,[driverId]);
 if(!driver.rowCount)return res.status(409).json({error:"السائق لم يعد مؤهلاً: تحقق من نشاطه ودوامه وآخر موقع"});
 const due=dueAt?new Date(dueAt):null;if(dueAt&&(!Number.isFinite(due.getTime())))return res.status(400).json({error:"موعد التسليم غير صالح"});
  const q=await pool.query("INSERT INTO delivery_jobs(title,latitude,longitude,assigned_driver_id,due_at) VALUES($1,$2,$3,$4,$5) RETURNING *",[String(title).trim(),latitude,longitude,driverId,due?due.toISOString():null]);
 res.status(201).json({job:q.rows[0]});
}));

app.use((err,_req,res,_next)=>{ console.error(err); res.status(500).json({error:"حدث خطأ داخلي"}); });
initDb().then(()=>server.listen(PORT,"0.0.0.0",()=>console.log(`TRKE1 API listening on ${PORT}`))).catch(e=>{console.error("Database initialization failed",e);process.exit(1);});
