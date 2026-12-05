# Auto-Scaling & Load Balancing Sistem War Tiket (Docker Swarm)

Simulasi sistem penjualan tiket konser (*flash crowd traffic*) untuk mata kuliah **Cloud Computing (3 SKS)**, Kelompok 1. Sistem ini berjalan di atas klaster Docker Swarm dengan arsitektur **Defense-in-Depth**, **pemisahan penuh CDN Edge vs Internal Load Balancer**, **segmentasi 4 overlay network (termasuk jalur LAN khusus `app-lan` ke tiap App Node.js)**, **3 Master + 3 Slave PostgreSQL 16 (Sharded HA)**, serta **Dedicated Backup Server**.

**Tim Pengembang (Kelompok 1)**
- Muhammad Ilham Nurcahyo (09040623063)
- Hafid Aji Fauzan (0920623027)
- Muhammad Daud Rizaldiansyah (09040623061)
- Davin Aryaguna Hermansyah (09020623020)

**Dokumen Terkait:** [Diagram Editable (draw.io)](docs/arsitektur-sistem-wartiket.drawio) | [Matriks Keamanan & Jaringan](docs/SECURITY_ACCESS_MATRIX.md) | [Panduan Presentasi & Paham Arsitektur](docs/PRESENTASI.md)

---

## Ringkasan Masalah & Arsitektur

Pada momen war tiket, ribuan permintaan datang bersamaan dalam hitungan detik. Sistem server tunggal rentan mengalami kehabisan memori (OOM), kelebihan penjualan akibat *race condition* (*overselling*), serta lumpuh total ketika satu komponen mati (*single point of failure*).

Proyek ini memisahkan tanggung jawab ke dalam **Zona Edge CDN** + **6 Lapisan Origin** di atas **4 jaringan overlay tersegmentasi** (`wartiket-net`, `cdn-lan`, `app-lan`, `data-lan`):

1. **Zona Edge Static (CDN Terpisah dari LB):** `wartiket_cdn` (2 replika HA) menangani seluruh aset statis (`/cdn/*`, `/img/*`, `/css/*`, `/js/*`, dan subdomain `cdn.wartiketkonser.id`) dengan pull-through cache ke origin `wartiket_minio` (S3 bucket `wartiket-assets`) melalui jaringan privat `cdn-lan` (`10.10.4.0/24`). Permintaan aset statis **tidak pernah menyentuh Load Balancer maupun App Workers**.
2. **Layer 1 (Perimeter Security — DMZ `wartiket-net`):** `wartiket_waf` (2 replika HA) adalah satu-satunya layanan yang membuka port publik `80` dan `443`. WAF menyaring pola SQLi, XSS, LFI, scanner bot (`HTTP 403`), dan rate-limit, mengalihkan probe jebakan (`/wp-admin`, `/.env`, `/phpmyadmin`) ke `wartiket_honeypot`, serta memisahkan trafik statis (`wartiket_cdn`) dari trafik dinamis (`wartiket_nginx`).
3. **Layer 2 (Dedicated Internal Load Balancer — Tanpa CDN):** `wartiket_nginx` (2 replika HA) fokus 100% mendistribusikan trafik dinamis (API, auth, antrean, checkout) ke pool worker Node.js melalui jalur LAN khusus `app-lan` (`10.10.2.0/24`, `internal: true`) dengan failover otomatis (`proxy_next_upstream`).
4. **Layer 3 (Stateless App Workers via `app-lan`):** `wartiket_app` (elastis 2 hingga 8 replika, batas `0.25 vCPU` dan `256 MB` RAM per node) terisolasi penuh dari DMZ/publik. Setiap worker menerima koneksi privat dari LB lewat `app-lan` (`10.10.2.11–18`) untuk menangani HS256 JWT, RBAC/IDOR, antrean ruang tunggu, serta *2-Step Checkout* (hold kursi 5 menit `PENDING` lalu konfirmasi `PAID` atau otomatis `EXPIRED`).
5. **Layer 4 & 5 (Cache + Sharded DB HA via `data-lan` `10.10.3.0/24`):**
   - `wartiket_redis` menyimpan data non-finansial: sesi login stateless, antrean FIFO, hot cache, dan penguncian stok/kursi atomik berbasis skrip Lua.
   - `wartiket_pgbouncer` menyatukan koneksi tulis (`transaction pooling`, 30 pool/shard) ke **3 Master PostgreSQL 16** (`concert_id % 3`, role `app_writer`). Setiap master mereplikasi data secara *streaming WAL* ke **3 Slave Read Replica** (role `app_reader`, *SELECT-only*) untuk query baca.
6. **Layer 6 (Dedicated Backup & DR Server):** `wartiket_backup` menjalankan backup terjadwal terkompresi ke volume terpisah `backup-data` (retensi 7 siklus) dengan sumber data yang jelas: **`pg_dump` dari 3 Slave Read Replica** (memakai `app_reader` agar **tidak membebani Master**), **snapshot Redis AOF/RDB (`:ro`)**, dan **sync aset MinIO S3 (`:ro`)**.

![Arsitektur Sistem War Tiket — Pemisahan CDN vs LB, App LAN, 3 Master 3 Slave, dan Backup Server](docs/diagram_arsitektur_sistem.png)

<details>
<summary>Lihat versi diagram alur Mermaid</summary>

```mermaid
flowchart TD
    U["Pembeli / k6 (10-1.000 VU)"] -->|"1a. File Statis (/cdn,/img,/css,/js)"| CDN
    U -->|"1b. Data & Checkout (Port 80/443)"| WAF
    ATK["Penyerang / Scanner"] -.->|"Serangan / Scan"| WAF

    subgraph EDGE["Zona Edge: CDN & Aset (cdn-lan 10.10.4.0/24 • Terpisah dari LB)"]
        CDN["Server CDN Edge (2x HA)<br/>0,25 vCPU • 256 MB"]
        MINIO[("MinIO S3 Origin (:9000)<br/>0,25 vCPU • 384 MB")]
        CDN -.->|"Cache Kosong"| MINIO
    end

    subgraph L1["Layer 1: Keamanan Gerbang Masuk (DMZ wartiket-net)"]
        WAF["WAF Nginx (2x HA • Port 80/443)<br/>0,25 vCPU • 128 MB"]
        BLK["Diblokir (HTTP 403)"]
        HP["Honeypot (:8081)<br/>0,10 vCPU • 64 MB"]
        WAF -.->|"SQLi/XSS/LFI/Bot"| BLK
        WAF -.->|"Jebakan"| HP
    end

    subgraph L2["Layer 2: Load Balancer Internal (Tanpa CDN)"]
        LB["Load Balancer Nginx (2x HA)<br/>0,25 vCPU • 256 MB"]
    end

    APPLAN["Jalur LAN Khusus App: app-lan (10.10.2.0/24 • internal)"]

    subgraph L3["Layer 3: Server Aplikasi Node.js (0,25 vCPU • 256 MB / node)"]
        A1["App 1 (10.10.2.11)"]
        A2["App 2 (10.10.2.12)"]
        A3["App 3 (10.10.2.13)"]
        A4["App 4..8 (Auto-Scale)"]
    end

    DATALAN["Jalur LAN Khusus Data: data-lan (10.10.3.0/24 • internal)"]

    subgraph L45["Layer 4 & 5: Redis + 3 Master 3 Slave PG 16"]
        REDIS[("Redis 7 (:6379)<br/>0,25 vCPU • 256 MB")]
        PGB["PgBouncer (:5432)<br/>0,25 vCPU • 128 MB"]
        M["3 Master Primary (Shard 1..3)<br/>3x (0,35 vCPU • 384 MB)"]
        S["3 Slave Read Replicas (Shard 1..3)<br/>3x (0,25 vCPU • 256 MB)"]
        PGB --> M
        M -.->|"Sinkron WAL"| S
    end

    subgraph L6["Layer 6: Server Backup & Pemulihan"]
        BAK["Server Backup (wartiket_backup)<br/>0,25 vCPU • 256 MB"]
        BVOL[("Penyimpanan Backup (backup-data)")]
        BAK --> BVOL
    end

    WAF -->|"2. Trafik Aman"| LB
    LB -->|"3. Bagi Beban"| APPLAN
    APPLAN --> A1 & A2 & A3 & A4
    A1 & A2 & A3 & A4 --> DATALAN
    DATALAN -->|"Sesi & Kunci Stok"| REDIS
    DATALAN -->|"Tulis (WRITE)"| PGB
    DATALAN -->|"Baca (READ)"| S
    S -.->|"Backup 3 Slave (app_reader)"| BAK
    REDIS -.->|"Salin AOF/RDB (:ro)"| BAK
    MINIO -.->|"Salin Aset (:ro)"| BAK
```

</details>

---

## Spesifikasi Layanan Klaster & Segmentasi Jaringan

Seluruh layanan dikonfigurasi di [docker-compose.yml](docker-compose.yml) dan [docker-compose.monitoring.yml](docker-compose.monitoring.yml) dengan batas CPU/RAM eksplisit (cgroups):

| Layanan Swarm | Image | Replika | Batas CPU / RAM | Jaringan Overlay | Peran Utama |
|---|---|---|---|---|---|
| `wartiket_waf` | `wartiket-waf:latest` | 2 (HA) | 0.25 vCPU / 128 MB | `wartiket-net` | Gerbang publik `80/443`, filter SQLi/XSS/LFI/bot, rate-limit, dispatch static vs dynamic |
| `wartiket_honeypot` | `wartiket-honeypot:latest` | 1 | 0.10 vCPU / 64 MB | `wartiket-net` | Jebakan `/wp-admin`, `/.env`, `/phpmyadmin` + metrik Prometheus `:8081` |
| `wartiket_cdn` | `wartiket-cdn:latest` | 2 (HA) | 0.25 vCPU / 256 MB | `wartiket-net`, `cdn-lan` | **Dedicated CDN Edge Cache** (`proxy_cache`) khusus aset statis — terpisah dari LB |
| `wartiket_minio` | `bitnamilegacy/minio:latest` | 1 | 0.25 vCPU / 384 MB | `cdn-lan` | Object storage S3 origin untuk poster, CSS, dan JS (`wartiket-assets`) |
| `wartiket_nginx` | `wartiket-nginx:latest` | 2 (HA) | 0.25 vCPU / 256 MB | `wartiket-net`, `app-lan` | **Dedicated Internal Load Balancer** khusus trafik dinamis ke App Workers (tanpa CDN) |
| `wartiket_app` | `wartiket-app:latest` | 2 (skala 2 s.d. 8) | 0.25 vCPU / 256 MB | `app-lan`, `data-lan` | Stateless API workers (terisolasi dari DMZ), 2-step checkout, shard router |
| `wartiket_redis` | `redis:7-alpine` | 1 | 0.25 vCPU / 256 MB | `data-lan` | Session store, antrean waiting room, hot cache, atomic lock (AOF/RDB) |
| `wartiket_pgbouncer` | `edoburu/pgbouncer:latest` | 1 | 0.25 vCPU / 128 MB | `data-lan` | Transaction pooler (maks. 1.000 klien ke `wartiket_shard1..3`) |
| `wartiket_db-shard1..3-primary` | `postgres:16-alpine` | 3 (Master) | 0.35 vCPU / 384 MB | `data-lan` | 3 shard master (`concert_id % 3`, role `app_writer`) + WAL sender |
| `wartiket_db-shard1..3-replica` | `postgres:16-alpine` | 3 (Slave) | 0.25 vCPU / 256 MB | `data-lan` | 3 shard hot standby replica (role `app_reader`, *SELECT-only*) + sumber `pg_dump` |
| `wartiket_backup` | `wartiket-backup:latest` | 1 | 0.25 vCPU / 256 MB | `data-lan`, `cdn-lan` | **Dedicated Backup Server**: `pg_dump` 3 Slave + Redis AOF/RDB + MinIO S3 ke `backup-data` |
| `monitoring_*` (4 layanan) | Prom/Grafana/cAdv/NodeExp | 4 | 0.85 vCPU / 896 MB total | `wartiket-net` | Observabilitas CPU, RAM, Network RX/TX, dan log serangan Honeypot |

**Total Batas Resource Klaster (cgroups):**
- **Stack Utama (`wartiket`) — Baseline 2 App Worker:** `4,90 vCPU` / `4,80 GB RAM` (`+ Monitoring = 5,75 vCPU / 5,70 GB RAM`).
- **Stack Utama (`wartiket`) — Peak 8 App Worker:** `6,40 vCPU` / `6,34 GB RAM` (`+ Monitoring = 7,25 vCPU / 7,23 GB RAM`) — aman di laptop 16 GB RAM.

**Target SLA Perkuliahan (3 SKS):**
- Batas worker aplikasi: `0.25 CPU` dan `256 MB` RAM per replika.
- Ramp-up beban k6 ([load-test/load-test.js](load-test/load-test.js)): 10 VU (30 dtk) -> 100 VU (45 dtk) -> 500 VU (45 dtk) -> 1.000 VU (60 dtk).
- Ambang performa: `p(95) < 200 ms`, tingkat kegagalan server `< 1%`, dan `0%` *overselling*.
- Skenario Disaster Recovery: mematikan 2 container worker secara paksa di tengah beban tanpa memutus transaksi klien.

---

## Mekanisme Anti-Overselling (Redis Lua & 2-Step Checkout)

Untuk mencegah dua pengguna membeli kursi yang sama secara bersamaan, sistem memadukan penguncian atomik di memori Redis dengan transaksi CTE di PostgreSQL:

1. **Pengurangan Stok Atomik di Redis:** [app/src/config/redis.js](app/src/config/redis.js) mengeksekusi skrip Lua *single-threaded* sehingga pembacaan dan pengurangan stok tidak dapat disela request lain.
2. **2-Step Checkout (TTL 5 Menit):** `POST /api/tickets/reserve` mengunci kursi dengan status `PENDING` (HTTP `201`) selama 300 detik. Pembayaran diselesaikan melalui `POST /api/tickets/confirm` (`PAID`, HTTP `200`).
3. **Auto-Expiry Sweeper:** Jika batas waktu 5 menit habis, sweeper berkala di [app/src/controllers/ticketController.js](app/src/controllers/ticketController.js) menandai pesanan `EXPIRED` (`FOR UPDATE OF b SKIP LOCKED`), melepas kursi kembali ke `Available`, dan mengembalikan stok Redis.

```lua
-- Skrip Lua atomik di app/src/config/redis.js
local current = tonumber(redis.call('GET', KEYS[1]) or '0')
if current > 0 then
    redis.call('DECR', KEYS[1])
    return current - 1
else
    return -1
end
```

---

## Cara Menjalankan Sistem

**Prasyarat:** [Docker Desktop](https://www.docker.com/products/docker-desktop/) aktif dan Node.js v18+ (untuk menjalankan skrip verifikasi di host).

### Metode 1-Klik (Windows)

| Perintah | Fungsi |
|---|---|
| `.\start.bat` | Mengaktifkan Docker Swarm, mem-build 6 image terbaru (`app`, `nginx`, `cdn`, `waf`, `honeypot`, `backup`), dan men-deploy stack `wartiket` (`--prune`) |
| `.\status.bat` | Menampilkan status layanan Swarm, daftar container aktif, dan hasil `/health` |
| `.\scale.bat 8` | Mengubah jumlah worker `wartiket_app` menjadi 8 replika (atau angka lain) |
| `npm run autoscaler` | Menjalankan daemon auto-scaler otomatis (skala 2 <-> 8 worker berdasarkan CPU dan antrean) |
| `.\run-k6.bat` | Menjalankan uji beban k6 1.000 VU selama 3 menit |
| `.\dr-test.bat` | Mensimulasikan Disaster Recovery (mematikan 2 worker secara paksa lalu menguji failover) |
| `.\stop.bat` | Menghapus stack `wartiket` beserta seluruh container aktif |

### Metode Manual (Docker CLI)

```bash
docker swarm init

docker build -t wartiket-app:latest ./app
docker build -t wartiket-nginx:latest ./nginx
docker build -t wartiket-cdn:latest -f cdn/Dockerfile .
docker build -t wartiket-waf:latest -f waf/Dockerfile .
docker build -t wartiket-honeypot:latest ./honeypot
docker build -t wartiket-backup:latest ./backup

docker stack deploy --prune -c docker-compose.yml wartiket
docker stack deploy -c docker-compose.monitoring.yml monitoring
docker stack services wartiket
docker network ls --filter "name=wartiket"
```

**Verifikasi Backup Manual (1 Siklus Instan):**
```bash
docker exec $(docker ps -q -f name=wartiket_backup) /usr/local/bin/backup.sh --once
docker exec $(docker ps -q -f name=wartiket_backup) cat /backups/latest-status.json
```

**Akses Layanan Lokal:**
- Aplikasi War Tiket: `http://localhost` (atau `https://wartiketkonser.id` setelah menjalankan `.\aktifkan-domain-wartiketkonser.bat` dan `.\install-ssl-cert.bat`)
- Panel Admin: `http://localhost/admin` (demo akun admin: `admin@wartiket.id` / `password123`)
- Endpoint Kesehatan & Topologi: `http://localhost/health`, `http://localhost/cdn-health`, `http://localhost/nginx-health`, dan `http://localhost/api/system/info`
- Grafana Monitoring: `http://localhost:3000` (`admin` / `cloud2026`)
- Prometheus Targets: `http://localhost:9090/targets`

---

## Pengujian & Verifikasi

| Suite Pengujian | Perintah | Cakupan Verifikasi |
|---|---|---|
| Unit Test Backend | `npm run test:unit` | Skrip Lua, routing 3 shard, JWT/RBAC, password guard, 2-step hold/expiry, fallback read replica, honeypot |
| Integrasi 6 Pilar Arsitektur | `npm run test:revised` | WAF (`403`), Honeypot trap, CDN terpisah (`wartiket-cdn-edge`, `MISS -> HIT`) vs Pure LB, 3 Master + 3 Slave via PgBouncer, RBAC/IDOR, 2-step TTL (`410`) |
| Race Condition (20 User, 1 Kursi) | `node tests/verify-concurrency-and-lock.js` | Membuktikan tepat 1 pemenang (`200`), 19 penolakan (`409`), dan 0 error `5xx` |
| Distribusi Load Balancer | `npm test` | Mengirim 20 request paralel dan memeriksa sebaran `ServedBy` antar container |
| E2E Browser (Desktop + Mobile) | `node tests/e2e-war-tiket.mjs` | Login 2 POV, routing SPA, war kursi hingga E-Ticket cetak, anti-stuck, layout mobile `320px/360px/390px` |
| Uji Beban k6 (1.000 VU) | `.\run-k6.bat` | Ramp-up 3 menit untuk alur login, browse katalog/CDN, serta reserve & confirm |
| Failover & Demo Pertemuan 3 s.d. 5 | `.\demo-pertemuan-3.ps1`, `-4.ps1`, `-5.ps1` | Runner interaktif untuk skala 2 vs 8 replika, DR kill worker/Redis, dan pemantauan Grafana |

---

## Struktur Repositori

```text
├── cdn/                         # Zona Edge: Dedicated CDN Edge Cache (terpisah dari LB)
├── waf/                         # Layer 1: Perimeter WAF Nginx (port publik 80/443)
├── honeypot/                    # Layer 1: Decoy server internal (:8081) & /metrics Prometheus
├── nginx/                       # Layer 2: Dedicated Internal Load Balancer (tanpa CDN) & TLS lokal
├── app/                         # Layer 3: Express API workers (app-lan), SPA, schema/seed, unit test
├── db/                          # Layer 5: PgBouncer config, role least-privilege, skrip replikasi 3+3 PG16
├── backup/                      # Layer 6: Dedicated Backup Server (3 Slave DB + Redis + MinIO -> backup-data)
├── monitoring/                  # Prometheus config & Grafana dashboard provisioning
├── scripts/                     # Daemon dynamic auto-scaler (swarm-autoscaler.mjs)
├── load-test/                   # Skrip k6 (load-test.js, load-test-demo.js, load-test-failover.js, 1000-users)
├── tests/                       # Suite verifikasi otomatis (revised-architecture, concurrency-lock, e2e CDP)
├── docs/                        # Diagram draw.io/PNG, SECURITY_ACCESS_MATRIX.md, PRESENTASI.md
├── docker-compose.yml           # Stack utama Docker Swarm (4 Overlay Networks + 6 Layer + Backup)
├── docker-compose.monitoring.yml # Stack observabilitas (Prometheus, Grafana, cAdvisor, Node Exporter)
└── *.bat / demo-pertemuan-*.ps1 # Skrip operasional 1-klik dan demo kelas
```

---

## Panduan Presentasi & Progres (Pertemuan 1 s.d. 5)

Naskah presentasi 11 menit (7 menit pemaparan + live demo, 4 menit tanya jawab) beserta **Panduan Paham Arsitektur & Q&A Pembelaan 5 Poin Revisi Dosen** tersedia di [docs/PRESENTASI.md](docs/PRESENTASI.md).

| Pertemuan | Fokus & Luaran | Status | Artefak Utama |
|---|---|---|---|
| **Pertemuan 1** | Perancangan arsitektur, segmentasi 4 jaringan, spek CPU/RAM, dan `docker-compose.yml` | Selesai | [docs/diagram_arsitektur_sistem.png](docs/diagram_arsitektur_sistem.png), [docs/arsitektur-sistem-wartiket.drawio](docs/arsitektur-sistem-wartiket.drawio), [docker-compose.yml](docker-compose.yml) |
| **Pertemuan 2** | Deployment inti klaster Swarm dengan resource limits | Selesai | Stack `wartiket` (CDN terpisah + Pure LB + `app-lan` + 3+3 DB + Backup) dan [start.bat](start.bat) |
| **Pertemuan 3** | Uji skalabilitas dan load testing 10 hingga 1.000 VU | Selesai | [load-test/load-test.js](load-test/load-test.js), [demo-pertemuan-3.ps1](demo-pertemuan-3.ps1), [scripts/swarm-autoscaler.mjs](scripts/swarm-autoscaler.mjs) |
| **Pertemuan 4** | Simulasi Disaster Recovery (DR), failover, dan Backup Server | Selesai | [demo-pertemuan-4.ps1](demo-pertemuan-4.ps1), [dr-test.bat](dr-test.bat), [backup/backup.sh](backup/backup.sh) |
| **Pertemuan 5** | Monitoring Grafana/Prometheus, audit keamanan, dan demo final | Selesai | [docker-compose.monitoring.yml](docker-compose.monitoring.yml), [docs/SECURITY_ACCESS_MATRIX.md](docs/SECURITY_ACCESS_MATRIX.md), [docs/PRESENTASI.md](docs/PRESENTASI.md) |
