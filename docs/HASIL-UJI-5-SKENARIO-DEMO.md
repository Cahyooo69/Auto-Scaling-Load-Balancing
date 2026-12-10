# Laporan Hasil Pengujian Live 5 Skenario Demo — TiketWar Cloud Cluster

> **Waktu Pengujian:** 11 Desember 2026, 01:34–01:50 WIB  
> **Branch / Commit Dasar:** `main` (`0bc9465` + hardening `probePool` 1,5 detik di `app/src/config/db.js`)  
> **Arsitektur Aktif:** Docker Swarm 6 Lapisan (`wartiket_waf` &rarr; `wartiket_cdn` + `wartiket_minio` / `wartiket_nginx` &rarr; `wartiket_app` via `app-lan` &rarr; `wartiket_redis` + `wartiket_pgbouncer` + 3 Master & 3 Slave PostgreSQL 16 via `data-lan` &rarr; `wartiket_backup` + Stack `monitoring`).

---

## Ringkasan Rekapitulasi 5 Skenario

| No | Skenario Pengujian | Status | Ringkasan Bukti Output & Metrik |
|:---:|---|:---:|---|
| **1** | Manual Scale ke 2, Stateless Login, Matikan 2 Worker Awal, Nyalakan 2 Worker Baru (Tidak Logout) | **PASS** | Login `user@wartiket.id` tersimpan di `wartiket_redis` (`session:703c2ba9-...`, `TTL=3599s`). 2 worker awal (`91cac47de6cb`, `b7a245c2854d`) dimatikan total (`0` aktif) dan diganti 2 worker baru (`7d187b2754a7`, `2727e004d048`, overlap ID = `0`). Akses ulang Cookie `wt_session`, Bearer token, & JWT lama tetap `HTTP 200` (`authenticated: true`, `44` pesanan terbaca) di kedua worker baru tanpa login ulang. |
| **2** | Uji CDN Edge Cache (`MISS -> HIT`) & Isolasi Total dari LB/Node.js | **PASS** | Setelah disk cache `/var/cache/nginx/cdn/*` dibersihkan, 16 request aset statis (`/cdn/img/poster-coldplay.svg`, `poster-sheila.svg`, `poster-taylor.svg`, `/css/style.css`) 100% ditangani `wartiket_cdn` (`cache=MISS origin=10.10.4.5:9000 rt=0.003s` &rarr; `cache=HIT origin=- rt=0.000s`). Log `wartiket_nginx` (LB) = **`0`**, log `wartiket_app` = **`0`**. |
| **3** | Uji Autoscaling (Auto Scale-Up & Auto Scale-Down) | **PASS** | `scripts/swarm-autoscaler.mjs` memantau `wartiket_app` (`2..8`). Saat beban k6 (45s, 1.000 VU) mendorong CPU ke `20.8%–26.5%`, worker otomatis naik **`2 -> 4 -> 6 -> 8`** (`running=8`). Setelah beban berhenti (`CPU 0.0%–2.3%`, `Health 5–8ms`), worker otomatis turun **`8 -> 6 -> 4 -> 2`** dalam ~35 detik. |
| **4** | Uji Sharding Database (3 Master + 3 Slave, Degradasi Node & Auto-Sync WAL) | **PASS** | Transaksi deterministik (`concert_id % 3`): `TRX-S1-...` eksklusif di Shard 1, `TRX-S2-MXHWNDFY-EC09AB` di Shard 2, `TRX-S3-MXHWM1UD-E80C57` di Shard 3. Saat `wartiket_db-shard3-replica=0`, `/health` tetap `UP` (`FALLBACK_PRIMARY`), READ `60` kursi & WRITE Seat `E-07` (`TRX-S3-MXHWNP6I-ECABB9`) sukses `HTTP 200`. Saat re-join (`=1`), WAL `streaming` otomatis menyinkronkan record tersebut (`Primary=503 vs Slave=503`, `Match=True`). |
| **5** | Uji Disaster Recovery (Entri PC 1 &rarr; Tunggu 1 Menit &rarr; Matikan PC 1 &rarr; Restore PC 2) | **PASS** | 10 record unik (`DR-TEST-PC1-20261211014512-01..10`) dimasukkan ke 3 Master Shard (`4/3/3`). Dalam siklus backup 60 detik (`ts=20261210T184635Z`), `wartiket_backup` men-dump 3 Slave (`status=OK, dbSlaves=3/3`, `drRecordsInDump=10/10`). Setelah seluruh stack produksi PC 1 dimatikan (`0` container aktif), restore di node PC 2 terisolasi (`dr-pc2-recovery`) memulihkan **10 / 10 record** dan **100% Exact Table Match** (`users=1007`, `concerts=3`, `seats=1500`, `bookings=2654/505/506`). |

---

## Perbaikan Kecil yang Diterapkan Selama Pengujian

- **`app/src/config/db.js` (`probePool` & `checkDbConnection`):**
  Menambahkan *bounded connect probe* (`1500ms`) secara paralel untuk `writePool` dan `readPool` agar endpoint `/health` selalu merespons di bawah batas `timeout: 3s` healthcheck Docker meskipun salah satu node Read Replica dimatikan pada Skenario 4. Client yang terlambat selesai tetap dilepas (`client.release()`) agar tidak terjadi kebocoran koneksi pool.
- **`app/test.js` (`testCheckDbConnectionBoundedTimeout`):**
  Menambahkan unit test yang memverifikasi `checkDbConnection()` selesai `< 2500ms` dengan status `ok=true` dan `readReady=false` ketika replica menggantung.

---

## Bukti Output Terminal Asli per Skenario

### Skenario 1 — Stateless Login & Penggantian Total 2 Worker Aplikasi

```text
[1/4] 2 Worker Awal Aktif:
  b7a245c2854d wartiket_app.2.tneboulhulb49h3w652i2g8wj (Up 52 seconds (healthy))
  91cac47de6cb wartiket_app.1.ds03v8itqz5zuxucgwtn8ptn3 (Up 52 seconds (healthy))

[2/4] Login user@wartiket.id & Verifikasi Sesi di wartiket_redis:
  Login OK | servedBy=91cac47de6cb | user=user@wartiket.id | token=703c2ba9-e73...
  Redis key session:703c2ba9-e734-4603-95f3-93fde0330924 -> TTL=3599s | Value={"id":1007,"name":"User Penonton","email":"user@wartiket.id","phone":"081100000002","idCard":"3171000000000002","role":"user"}
  Pre-Kill /api/auth/session -> authenticated=True | servedBy=b7a245c2854d
  Pre-Kill /api/bookings/my-orders -> success=True | orders=44 | servedBy=91cac47de6cb

[3/4] Mematikan TOTAL 2 Worker Awal (scale=0) lalu Menyalakan 2 Worker Baru Pengganti (scale=2):
  Worker aktif setelah dimatikan: 0
  2 Worker Baru Aktif (Pengganti):
  7d187b2754a7 wartiket_app.1.nb009g5xkju96voszcsl7qp37 (Up 12 seconds (healthy))
  2727e004d048 wartiket_app.2.dfmpo3ndqvb76img2xoux1h0n (Up 12 seconds (healthy))
  Overlap Container ID lama vs baru: 0

[4/4] Uji Stateless Session TANPA LOGIN ULANG (Cookie wt_session, Bearer token, & JWT lama):
  Cookie Req #1 -> {"authenticated":true,"user":{"id":1007,"name":"User Penonton","email":"user@wartiket.id",...},"servedBy":"2727e004d048"} | HTTP:200
  Cookie Req #2 -> {"authenticated":true,"user":{"id":1007,"name":"User Penonton","email":"user@wartiket.id",...},"servedBy":"7d187b2754a7"} | HTTP:200
  Cookie Req #3 -> {"authenticated":true,"user":{"id":1007,"name":"User Penonton","email":"user@wartiket.id",...},"servedBy":"2727e004d048"} | HTTP:200
  Cookie Req #4 -> {"authenticated":true,"user":{"id":1007,"name":"User Penonton","email":"user@wartiket.id",...},"servedBy":"7d187b2754a7"} | HTTP:200
  Bearer Req    -> {"authenticated":true,"user":{"id":1007,"name":"User Penonton","email":"user@wartiket.id",...},"servedBy":"2727e004d048"} | HTTP:200
  /api/bookings/my-orders (JWT lama) -> HTTP 200 | success=True | orders=44 | servedBy=7d187b2754a7
```

---

### Skenario 2 — CDN Edge Cache (`MISS -> HIT`) & Isolasi 100% dari LB/App

```text
[1/4] Membersihkan disk cache /var/cache/nginx/cdn/* di semua replika wartiket_cdn...
  Cache dibersihkan. Timestamp mulai uji: 2026-12-10T18:38:58Z

[2/4] 4 request berurutan per aset (2 replika HA CDN):
  /cdn/img/poster-coldplay.svg : Req #1 MISS -> Req #2 MISS -> Req #3 HIT -> Req #4 HIT (semua HTTP/1.1 200 OK)
  /cdn/img/poster-sheila.svg   : Req #1 MISS -> Req #2 MISS -> Req #3 HIT -> Req #4 HIT (semua HTTP/1.1 200 OK)
  /cdn/img/poster-taylor.svg   : Req #1 MISS -> Req #2 MISS -> Req #3 HIT -> Req #4 HIT (semua HTTP/1.1 200 OK)
  /css/style.css               : Req #1 MISS -> Req #2 MISS -> Req #3 HIT -> Req #4 HIT (semua HTTP/1.1 200 OK)

[4/4] Audit Log Akses Sejak 2026-12-10T18:38:58Z (CDN vs LB wartiket_nginx vs App):
  wartiket_cdn hits   : 16 (semua aset statis ditangani CDN)
  wartiket_nginx hits : 0 (HARUS 0)
  wartiket_app hits   : 0 (HARUS 0)

  Sampel log wartiket_cdn:
    10.0.1.21 [10/Dec/2026:18:38:59 +0000] "GET /cdn/img/poster-coldplay.svg HTTP/1.1" 200 cache=MISS origin=10.10.4.5:9000 rt=0.003s
    10.0.1.21 [10/Dec/2026:18:38:59 +0000] "GET /cdn/img/poster-coldplay.svg HTTP/1.1" 200 cache=HIT origin=- rt=0.000s
    10.0.1.21 [10/Dec/2026:18:38:59 +0000] "GET /cdn/img/poster-sheila.svg HTTP/1.1" 200 cache=MISS origin=10.10.4.5:9000 rt=0.003s
    10.0.1.21 [10/Dec/2026:18:38:59 +0000] "GET /cdn/img/poster-sheila.svg HTTP/1.1" 200 cache=HIT origin=- rt=0.000s
    10.0.1.21 [10/Dec/2026:18:38:59 +0000] "GET /cdn/img/poster-taylor.svg HTTP/1.1" 200 cache=MISS origin=10.10.4.5:9000 rt=0.001s
    10.0.1.21 [10/Dec/2026:18:38:59 +0000] "GET /cdn/img/poster-taylor.svg HTTP/1.1" 200 cache=HIT origin=- rt=0.000s
    10.0.1.21 [10/Dec/2026:18:39:00 +0000] "GET /css/style.css HTTP/1.1" 200 cache=MISS origin=10.10.4.5:9000 rt=0.003s
    10.0.1.21 [10/Dec/2026:18:39:00 +0000] "GET /css/style.css HTTP/1.1" 200 cache=HIT origin=- rt=0.000s
```

---

### Skenario 3 — Auto-Scaling (`scripts/swarm-autoscaler.mjs`: Scale-Up & Scale-Down)

```text
Docker Swarm Auto-Scaler started for wartiket_app [2..8 replicas]
[01:39:54] Replicas=2 (running=2) | CPU=0.0% | Mem=6.5% | Health=108ms
[01:40:05] Replicas=2 (running=2) | CPU=20.8% | Mem=7.8% | Health=8ms
[01:40:08] Replicas=2 (running=2) | CPU=23.2% | Mem=9.3% | Health=160ms
>>> [AUTO-SCALE] Scaling wartiket_app -> 4 replicas...
[01:40:12] Replicas=4 (running=2) | CPU=23.2% | Mem=9.3% | Health=832ms
>>> [AUTO-SCALE] Scaling wartiket_app -> 6 replicas...
[01:40:19] Replicas=6 (running=6) | CPU=26.3% | Mem=8.2% | Health=458ms
>>> [AUTO-SCALE] Scaling wartiket_app -> 8 replicas...
[01:40:26] Replicas=8 (running=8) | CPU=25.7% | Mem=8.7% | Health=2334ms
[01:40:48] Replicas=8 (running=8) | CPU=2.3% | Mem=10.6% | Health=7ms
[01:40:51] Replicas=8 (running=8) | CPU=1.0% | Mem=10.6% | Health=8ms
[01:40:54] Replicas=8 (running=8) | CPU=0.5% | Mem=10.5% | Health=5ms
>>> [AUTO-SCALE] Scaling wartiket_app -> 6 replicas...
[01:40:58] Replicas=6 (running=8) | CPU=2.0% | Mem=10.5% | Health=8ms
>>> [AUTO-SCALE] Scaling wartiket_app -> 4 replicas...
[01:41:07] Replicas=4 (running=4) | CPU=2.3% | Mem=10.5% | Health=6ms
[01:41:16] Replicas=4 (running=4) | CPU=1.9% | Mem=9.4% | Health=7ms
>>> [AUTO-SCALE] Scaling wartiket_app -> 2 replicas...
[01:41:25] Replicas=2 (running=2) | CPU=0.0% | Mem=10.3% | Health=8ms

Ringkasan Skenario 3: Baseline=2 -> Peak=8 -> Final=2 | ReturnedToMin=True
```

---

### Skenario 4 — Sharding 3 Master + 3 Slave, Degradasi Replica & Auto-Sync WAL

```text
[1/4] Audit Status Replikasi WAL Awal (3 Master -> 3 Slave):
  Shard 1 : Master->Slave=[streaming | async | sent=0/57567D0 | replay=0/57567D0] | Slave pg_is_in_recovery=t
  Shard 2 : Master->Slave=[streaming | async | sent=0/5683F28 | replay=0/5683F28] | Slave pg_is_in_recovery=t
  Shard 3 : Master->Slave=[streaming | async | sent=0/54B0090 | replay=0/54B0090] | Slave pg_is_in_recovery=t

[2/4] Distribusi Deterministik (concert_id % 3):
  Concert 1 (Seat A-01) -> TRX-S1-MXHWM1AK-CD1378 | Shard 1 Primary=1, Slave=1 (Shard 2 & 3 = 0)
  Concert 2 (Seat E-06) -> TRX-S2-MXHWNDFY-EC09AB | Shard 2 Primary=1, Slave=1 (Shard 1 & 3 = 0)
  Concert 3 (Seat A-01) -> TRX-S3-MXHWM1UD-E80C57 | Shard 3 Primary=1, Slave=1 (Shard 1 & 2 = 0)

[3/4] Simulasi Degradasi (wartiket_db-shard3-replica=0):
  Running db-shard3-replica containers: 0
  Degraded /health -> status=UP | database=CONNECTED | databaseReplica=FALLBACK_PRIMARY
  READ Concert 3 (/api/concerts/3/seats) fallback Primary -> HTTP 200 | seatsReturned=60
  WRITE Concert 3 (Seat E-07) saat Slave MATI -> HTTP 200 | orderId=TRX-S3-MXHWNP6I-ECABB9 | shardId=3

[4/4] Re-Join (wartiket_db-shard3-replica=1) & Verifikasi Auto-Sync WAL:
  /health -> status=UP | database=CONNECTED | databaseReplica=CONNECTED
  Shard 3 Re-Join WAL=[streaming | sent=0/54C3668 | replay=0/54C3668] | Bookings Primary=503 vs Slave=503 | Match=True
  Record 'TRX-S3-MXHWNP6I-ECABB9' (ditulis saat Slave MATI) otomatis tersinkron ke Shard 3 Slave -> [TRX-S3-MXHWNP6I-ECABB9 | PAID | concert=3]
```

---

### Skenario 5 — Disaster Recovery (Entri PC 1 &rarr; Tunggu 1 Menit &rarr; Matikan PC 1 &rarr; Restore PC 2)

```text
Penanda Transaksi Uji DR: DR-TEST-PC1-20261211014512

[2/6] Total baris tabel utama di PC 1 (SEBELUM BENCANA):
  PC1 Shard 1 -> users=1007 | concerts=3 | seats=1500 | bookings=2654 | dr_records=4
  PC1 Shard 2 -> users=1007 | concerts=3 | seats=1500 | bookings=505  | dr_records=3
  PC1 Shard 3 -> users=1007 | concerts=3 | seats=1500 | bookings=506  | dr_records=3

[3/6] Siklus Backup Terjadwal Otomatis (BACKUP_INTERVAL_SEC=60):
  [+62s] Backup baru terdeteksi: ts=20261210T184635Z | status=OK | dbSlaves=3/3 | drRecordsInDump=10/10
  [Backup][20261210T184635Z] OK DB Slave: db-shard1-replica -> /backups/db/db-shard1-replica_20261210T184635Z.sql.gz
  [Backup][20261210T184635Z] OK DB Slave: db-shard2-replica -> /backups/db/db-shard2-replica_20261210T184635Z.sql.gz
  [Backup][20261210T184635Z] OK DB Slave: db-shard3-replica -> /backups/db/db-shard3-replica_20261210T184635Z.sql.gz
  [Backup][20261210T184635Z] OK Redis AOF/RDB -> /backups/redis/redis_20261210T184635Z.tar.gz
  [Backup][20261210T184635Z] OK MinIO S3 Assets -> /backups/minio/minio_20261210T184635Z.tar.gz
  [Backup][20261210T184635Z] Selesai (status=OK, dbSlaves=3/3, redis=1, minio=1)

[4/6] Matikan PC 1 (Total Outage — seluruh stack produksi = 0):
  Container produksi aktif di PC 1 saat outage: 0 (PC 1 MATI TOTAL)

[5/6] Pemulihan di Node PC 2 Terisolasi (dr-pc2-recovery dari volume wartiket_backup-data):
  PC2 Restored Shard 1 (db-shard1-replica_20261210T184635Z.sql.gz) -> users=1007 | concerts=3 | seats=1500 | bookings=2654 | dr_records=4 | MatchPC1=True
  PC2 Restored Shard 2 (db-shard2-replica_20261210T184635Z.sql.gz) -> users=1007 | concerts=3 | seats=1500 | bookings=505  | dr_records=3 | MatchPC1=True
  PC2 Restored Shard 3 (db-shard3-replica_20261210T184635Z.sql.gz) -> users=1007 | concerts=3 | seats=1500 | bookings=506  | dr_records=3 | MatchPC1=True

  Daftar 10 Record DR Terpulihkan di PC 2:
    Shard 1: DR-TEST-PC1-20261211014512-01, -04, -07, -10 (PAID)
    Shard 2: DR-TEST-PC1-20261211014512-02, -05, -08 (PAID)
    Shard 3: DR-TEST-PC1-20261211014512-03, -06, -09 (PAID)
  TOTAL DR RECORD PULIH DI PC 2: 10 / 10 | 100% Exact Table Match=True (RPO <= 1 menit, 0% data loss)
```
