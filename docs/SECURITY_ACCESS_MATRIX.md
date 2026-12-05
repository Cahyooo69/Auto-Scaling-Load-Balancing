# Security Access Matrix, Network Segmentation & Backup Policy

> **Disusun sesuai revisi arsitektur Dr. Moch Yasin** (*"Mengapa Server Besar Bisa Tumbang?"* + Revisi Diagram: Pemisahan CDN vs LB, Spek CPU/RAM Lengkap, Jalur LAN Khusus App, dan Dedicated Backup Server)  
> **Prinsip Utama:** *Defense-in-Depth*, *Least Privilege*, *Zero Public Internal Ports*, *Network Segmentation (4 Overlay LANs)*, *Read/Write Separation*, dan *Replication ≠ Backup*.

---

## 1. Inventaris Server / Service, Batas CPU/RAM & Segmentasi Jaringan

| No | Service (Docker Swarm) | Zona / Layer | Replika | CPU Limit | RAM Limit | Port Publik | Jaringan Overlay (`Subnet`) |
|---:|---|---|:---:|:---:|:---:|:---:|---|
| 1 | `wartiket_waf` | Layer 1 — WAF Perimeter (DMZ) | 2 (HA) | 0.25 vCPU | 128 MB | **80, 443** | `wartiket-net` (DMZ) |
| 2 | `wartiket_honeypot` | Layer 1 — Intrusion Trap | 1 | 0.10 vCPU | 64 MB | *(Tertutup)* | `wartiket-net` (`:8081`) |
| 3 | `wartiket_cdn` | Zona Edge — **Dedicated CDN Cache** | 2 (HA) | 0.25 vCPU | 256 MB | *(Via Edge 80/443)* | `wartiket-net`, `cdn-lan` (`10.10.4.0/24`) |
| 4 | `wartiket_minio` | Zona Edge — Object Storage (S3) | 1 | 0.25 vCPU | 384 MB | *(Tertutup)* | `cdn-lan` (`10.10.4.0/24` • `:9000`) |
| 5 | `wartiket_minio-init` | Zona Edge — Asset Seeder *(one-shot)* | 1 | 0.15 vCPU | 128 MB | *(Tertutup)* | `cdn-lan` (`10.10.4.0/24`) |
| 6 | `wartiket_nginx` | Layer 2 — **Dedicated Internal LB** | 2 (HA) | 0.25 vCPU | 256 MB | *(Tertutup)* | `wartiket-net`, `app-lan` (`10.10.2.0/24`) |
| 7 | `wartiket_app` | Layer 3 — Stateless API Workers | 2 → 8 | 0.25 vCPU | 256 MB | *(Tertutup)* | `app-lan` (`10.10.2.0/24`), `data-lan` (`10.10.3.0/24`) |
| 8 | `wartiket_redis` | Layer 4 — Session, Queue, Hot Cache | 1 | 0.25 vCPU | 256 MB | *(Tertutup)* | `data-lan` (`10.10.3.0/24` • `:6379`) |
| 9 | `wartiket_pgbouncer` | Layer 5 — DB Pooler & Write Router | 1 | 0.25 vCPU | 128 MB | *(Tertutup)* | `data-lan` (`10.10.3.0/24` • `:5432`) |
| 10 | `wartiket_db-shard1..3-primary` | Layer 5 — 3 Shard Master (WRITE) | 3 | 0.35 vCPU | 384 MB | *(Tertutup)* | `data-lan` (`10.10.3.0/24` • `:5432`) |
| 11 | `wartiket_db-shard1..3-replica` | Layer 5 — 3 Shard Slave (READ) | 3 | 0.25 vCPU | 256 MB | *(Tertutup)* | `data-lan` (`10.10.3.0/24` • `:5432`) |
| 12 | `wartiket_backup` | Layer 6 — **Dedicated Backup Server** | 1 | 0.25 vCPU | 256 MB | *(Tertutup)* | `data-lan` (`10.10.3.0/24`), `cdn-lan` (`10.10.4.0/24`) |
| 13 | `monitoring_prometheus` | Observability — Metrics TSDB | 1 | 0.25 vCPU | 256 MB | `9090` *(lokal)* | `wartiket-net` |
| 14 | `monitoring_grafana` | Observability — Dashboard UI | 1 | 0.25 vCPU | 256 MB | `3000` *(lokal)* | `wartiket-net` |
| 15 | `monitoring_cadvisor` | Observability — Container Metrics | 1 | 0.25 vCPU | 256 MB | `8080` *(lokal)* | `wartiket-net` |
| 16 | `monitoring_node-exporter` | Observability — Host OS Metrics | 1 | 0.10 vCPU | 128 MB | *(Tertutup)* | `wartiket-net` |

> **Port Hardening & Isolasi LAN:** Hanya port **80 (HTTP)** dan **443 (HTTPS/TLS 1.2+)** pada `wartiket_waf` yang dibuka ke publik. Jaringan `app-lan` (`10.10.2.0/24`), `data-lan` (`10.10.3.0/24`), dan `cdn-lan` (`10.10.4.0/24`) memakai flag `internal: true` (tanpa akses keluar ke internet dan terisolasi satu sama lain).

---

## 2. Daftar User, Kredensial & Hak Akses (*Least Privilege*)

> *Catatan Demo Kuliah:* Nilai kredensial di bawah adalah kredensial lingkungan praktikum lokal (`docker-compose.yml`). Di lingkungan produksi wajib dipindah ke Docker Secrets / Vault dan dirotasi berkala.

| Komponen | Username / Identity | Password / Secret (Env Praktikum) | Scope & Hak Akses Minimal (*Least Privilege*) | Larangan Eksplisit |
|---|---|---|---|---|
| **PostgreSQL Primary** | `wartiket` | `wartiket_secret` | Admin DDL — **hanya dipakai sekali saat boot** untuk migrasi skema (`schema.sql` / `seed.sql`). | Tidak dipakai oleh request transaksi/runtime API. |
| **PostgreSQL Primary (via PgBouncer)** | `app_writer` | `writer_secret_2026` | `SELECT, INSERT, UPDATE, DELETE` pada tabel `public` + `USAGE, SELECT` pada sequences. | **Dilarang** `CREATE`, `DROP`, `ALTER`, `TRUNCATE`, atau akses superuser. |
| **PostgreSQL Read Replica & Backup** | `app_reader` | `reader_secret_2026` | **`SELECT` ONLY** pada tabel & sequences `public` (query baca API + `pg_dump` dari 3 Slave oleh `wartiket_backup`). | **Dilarang** `INSERT`, `UPDATE`, `DELETE`, `USAGE` sequence, dan DDL. |
| **PostgreSQL Streaming Replication** | `replicator` | `replicator_secret_2026` | **`REPLICATION` ONLY** untuk `pg_basebackup` dan WAL streaming Primary → Replica. | **Dilarang** membaca/mengubah tabel aplikasi (`SELECT` ditolak). |
| **MinIO Object Storage** | `wartiket_minio` | `minio_secret_2026` | Pengelolaan bucket aset statis `wartiket-assets` (download via `wartiket_cdn` di `cdn-lan`). | Bucket tidak menerima upload dari publik dan tidak terhubung ke LB/App. |
| **Dedicated Backup Server** | `app_reader` + Mount `:ro` | `reader_secret_2026` | `pg_dump` **khusus dari 3 Slave**, arsip Redis AOF/RDB (`:ro`), dan arsip MinIO S3 (`:ro`) ke `backup-data`. | **Dilarang** menulis ke DB/Redis/MinIO dan **tidak pernah menyentuh Master Primary**. |
| **Aplikasi API (Buyer)** | `user@wartiket.id` (`role: user`) | `password123` | Login stateless (JWT + Redis session), lihat katalog/kursi, `reserve`/`confirm`/`buy` atas `userId` sendiri, lihat `my-orders`. | Ditolak (`403`) melakukan IDOR atas `userId` lain atau `POST /api/tickets/reset`. |
| **Aplikasi API (Admin/Ops)** | `admin@wartiket.id` (`role: admin`) / `X-Admin-Key` | `password123` / `wartiket-admin-2026` | Akses `/api/tickets/reset`, `/api/admin/security-summary` (audit WAF & Honeypot), dashboard DevOps. | Hanya tersedia untuk role `admin`/`lecturer` atau ops key internal. |
| **Grafana Monitoring** | `admin` | `cloud2026` | Read-only visualisasi metrik cAdvisor, Node Exporter, & Honeypot (`GF_USERS_ALLOW_SIGN_UP=false`). | Tidak ada akses tulis ke DB atau aplikasi. |

---

## 3. Matriks Pola Komunikasi Antar-Layer & Jalur LAN

| Sumber (Source) | Tujuan (Destination) | Jaringan LAN | Protokol & Port | Jalur & Kebijakan |
|---|---|---|---|---|
| Client / Internet | `wartiket_waf` (Edge 80/443) | Publik → `wartiket-net` | HTTP `80` / HTTPS `443` | Inspeksi SQLi, XSS, LFI, Bad-Bot, Rate Limit, serta pemisahan static vs dynamic. |
| `wartiket_waf` | `wartiket_honeypot` | `wartiket-net` | HTTP `8081` | **Hanya** path jebakan (`/wp-admin`, `/wp-login.php`, `/phpmyadmin`, `/.env`, `/config.php`, `/.git`). |
| `wartiket_waf` (Edge Dispatch) | `wartiket_cdn` | `wartiket-net` | HTTP `80` | **Khusus aset statis** (`cdn.wartiketkonser.id`, `/cdn/*`, `/img/*`, `/css/*`, `/js/*`) — **bypass total LB & App**. |
| `wartiket_cdn` | `wartiket_minio` | **`cdn-lan` (`10.10.4.0/24`)** | HTTP `9000` | Pull-through origin fetch saat *Cache Miss* (fallback lokal di image CDN, 0% ketergantungan ke App). |
| `wartiket_waf` | `wartiket_nginx` (Pure LB) | `wartiket-net` | HTTP `80` | **Khusus trafik dinamis** (`/`, `/api/*`, `/tickets/*`, `/health`) yang lolos WAF. |
| `wartiket_nginx` (Pure LB) | `wartiket_app` (App 1..8) | **`app-lan` (`10.10.2.0/24`)** | HTTP `3000` | **Jalur LAN khusus** LB → masing-masing container Node.js via Swarm Routing Mesh + failover `proxy_next_upstream`. |
| `wartiket_app` | `wartiket_nginx:8085` → `honeypot:8081` | `app-lan` → `wartiket-net` | HTTP `8085` (internal) | Relay audit read-only untuk `/api/admin/security-summary` tanpa membuka DMZ ke App Workers. |
| `wartiket_app` | `wartiket_redis` | **`data-lan` (`10.10.3.0/24`)** | TCP `6379` | Stateless login session, waiting queue, hot cache, & temporary seat lock (non-finansial). |
| `wartiket_app` (Write) | `wartiket_pgbouncer` → `db-shard1..3-primary` | **`data-lan` (`10.10.3.0/24`)** | TCP `5432` | Transaction pooling (`1.000 client → 30 pool/shard`), role `app_writer`, 2-step ACID TTL 5 menit. |
| `wartiket_app` (Read) | `db-shard1..3-replica` | **`data-lan` (`10.10.3.0/24`)** | TCP `5432` | Query `SELECT` (katalog, kursi, user, riwayat), role `app_reader`. Auto-failover ke Primary jika Replica mati. |
| `db-shard1..3-replica` | `db-shard1..3-primary` | **`data-lan` (`10.10.3.0/24`)** | TCP `5432` | Streaming WAL replication asinkron memakai role `replicator`. |
| **`wartiket_backup`** | **`db-shard1..3-replica`** | **`data-lan` (`10.10.3.0/24`)** | TCP `5432` | **`pg_dump` terjadwal** (`.sql.gz`, role `app_reader`) **dari 3 Slave — BUKAN Master**. |
| **`wartiket_backup`** | **`redis-data` & `minio-data`** | Volume Mount `:ro` | Local FS `:ro` | Snapshot arsip **Redis AOF/RDB** & **MinIO S3 Assets** (`.tar.gz`) ke volume `backup-data` (retensi 7 siklus). |
| `monitoring_prometheus` | `cadvisor:8080`, `node-exporter:9100`, `honeypot:8081` | `wartiket-net` | HTTP (internal) | Scrape metrik setiap 5 detik. |

---

## 4. Kebijakan Sharding, Anti Split-Brain & Backup vs Replikasi

1. **Horizontal Sharding Berbasis `concert_id % 3`:**
   - Shard 1 = Konser 1 (Coldplay), Shard 2 = Konser 2 (Sheila on 7), Shard 3 = Konser 3 (Taylor Swift).
   - Masing-masing shard memiliki 1 Primary Master + 1 Hot Standby Read Replica sehingga lonjakan satu konser tidak melumpuhkan shard konser lain.
2. **Replication ≠ Backup:**
   - **Streaming WAL Replication (Master → Slave)** melindungi dari **hardware/container crash** (*High Availability*), tetapi jika terjadi *human error* (`DROP TABLE` atau salah `DELETE`) atau serangan korupsi data di Master, perintah penghapusan itu ikut tereplikasi ke Slave dalam milidetik.
   - **Dedicated Backup Server (`wartiket_backup`)** menyimpan **snapshot historis terkompresi (7 siklus retensi)** di volume terpisah `backup-data` (siap dikirim ke offsite/cold storage). Backup ditarik dari **3 Slave Read Replica** (bukan Master) agar I/O `pg_dump` tidak mengganggu transaksi war tiket di Master.
3. **Pencegahan Split-Brain (Skala Produksi Multi-Node):**
   - Pada klaster produksi multi-AZ, promosi otomatis Slave menjadi Master baru menggunakan konsensus **Patroni + etcd (quorum ≥ 3 node)** beserta *fencing* (`pg_rewind`) pada Master lama saat menyala kembali, sehingga tidak pernah ada dua Master aktif bersamaan.
