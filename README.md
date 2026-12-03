# free5gc-core-camara

> [!NOTE]
> Part of **TEP (Telco Exposure & Programmability)**, which exposes 5G cores to applications through standard [CAMARA](https://camaraproject.org/) APIs. Start with the **[TEP documentation](https://p-net-emerging-networks-verticals.github.io/tep-architecture/)**: what TEP is, how its repositories fit together, and how to deploy it.
>
> This repository is the **free5GC demo**: a free5GC core with TEP and the CAMARA APIs on one VM. See [Deploying the free5GC demo](https://p-net-emerging-networks-verticals.github.io/tep-architecture/deploy-demo-free5gc/), or [Adding TEP to an existing free5GC](https://p-net-emerging-networks-verticals.github.io/tep-architecture/deploy-existing-free5gc/) if you already run a core.

A 5G standalone core for a **real gNB**, with network APIs on top, deployable on one VM with Docker Compose:

- **free5GC v4.3.0**: AMF, SMF, UPF, NRF, AUSF, UDM, UDR, PCF, NSSF, CHF, NEF and the WebUI to manage subscribers
- **free5gc-em**: the TEP (Telco Exposure & Programmability) API, exposing subscriber status and location from the core
- **CAMARA APIs** from [camara-tep](https://github.com/p-NET-Emerging-Networks-Verticals/camara-tep), backed by TEP: Device Reachability Status, Device Roaming Status and Device Location Verification, behind one Swagger UI

It is derived from [free5gc-compose](https://github.com/free5gc/free5gc-compose) (see [License](#license)), reduced to what a real-gNB deployment uses and tuned from running it with commercial phones.

```
                    ┌──────────────────────────── VM (Docker) ───────────────────────────────┐
 gNB ── N2 SCTP 38412 ──▶ AMF ─┐                                                            │
     ── N3 UDP 2152 ────▶ UPF ─┼── SMF, NRF, AUSF, UDM, UDR, PCF, NSSF, CHF, NEF ── MongoDB  │
                          │    │                                         ▲                  │
                          │    └──────────── free5gc-em (TEP API) ───────┘                  │
                          ▼                       ▲                                         │
                   internet (NAT)     CAMARA APIs + Swagger UI ◀── API consumers            │
                    └─────────────────────────────────────────────────────────────────────────┘
```

## Requirements

- A VM running **Ubuntu 20.04, 22.04 or 24.04**, x86-64, with at least 2 vCPU, 4 GB RAM and 20 GB disk. The stack uses about 1.3 GB of RAM when idle.
- Root access, to install Docker and the **gtp5g** kernel module the UPF needs. The module is built for the VM's own kernel, so the core can't run in an unprivileged container or on a host without kernel headers.
- Internet access during installation (packages, images, gtp5g sources) and for UE traffic.
- A gNB that can reach the VM over IP (SCTP for N2, UDP for N3), and SIMs whose PLMN, keys and OPc you know.

## Install

### 1. Prepare the host (once)

```bash
git clone https://github.com/p-NET-Emerging-Networks-Verticals/free5gc-core-camara.git
cd free5gc-core-camara
chmod +x scripts/prepare-host.sh
sudo scripts/prepare-host.sh
```

[`prepare-host.sh`](scripts/prepare-host.sh) is safe to run again. It skips what's already done and:

- installs Docker Engine and its compose plugin from Docker's repository, and adds you to the `docker` group (log out and in again afterwards)
- builds and installs **gtp5g v0.10.2** through DKMS, so it is rebuilt by itself after kernel upgrades. This is the version the v4.3.0 UPF works with; newer gtp5g (0.10.3 and later) needs a newer UPF.
- loads `sctp`, `udp_tunnel` and `gtp5g` now and at every boot, and turns IPv4 forwarding on

### 2. Configure the site

```bash
cp .env.example .env
nano .env               # PLMN, TAC, slice, DNN, UE pool, the addresses the gNB uses
chmod +x scripts/configure.sh
scripts/configure.sh
```

[`.env.example`](.env.example) documents every setting. The ones you will usually change:

| Setting | Example | What it is |
|---|---|---|
| `MCC`, `MNC` | `001`, `01` | PLMN: must match the gNB and the SIMs |
| `TAC` | `000064` | Tracking Area Code, **3-byte hex**: `000064` is TAC 100 |
| `SST`, `DNN` | `1`, `internet` | The single slice (no SD) and the data network (APN) UEs use |
| `N2_IP` | `192.168.10.5` | VM address the gNB connects to for NGAP |
| `N3_IP` | `192.168.20.5` | VM address the gNB sends user traffic to. Can be the same as `N2_IP` |
| `N6_IF`, `N6_GW` | `ens7`, empty | Interface (and gateway) UE traffic reaches the internet by. Empty: the host's default route. See [N6](#n6-internet-access-for-ues) |
| `API_BIND_IP` | `0.0.0.0` | Where the WebUI and the APIs are published. See [Security](#security) |

Left empty, `N2_IP` and `N3_IP` take the address of the interface that holds the default route.

[`configure.sh`](scripts/configure.sh) checks the values, tests internet access through N6, and renders the network functions' configuration in `config/` from [`templates/`](templates/). Run it again after every change to `.env`, then restart the stack.

#### N6: internet access for UEs

UE traffic leaves the UPF through NAT, then Docker's NAT, then the host. With `N6_IF` empty it follows the host's default route. That's fine on a VM with one network. On a VM with several networks there may be **several default routes** (one per DHCP interface), and the kernel uses whichever comes first, possibly one with no internet. UEs then register and get an address, but no data. `configure.sh` warns when it sees several default routes or can't reach `UE_DNS`.

To choose the interface, find the ones with internet access:

```bash
for i in $(ls /sys/class/net); do ping -c1 -W2 -I $i 8.8.8.8 >/dev/null 2>&1 && echo $i; done
```

Then set `N6_IF` (and `N6_GW` if the interface has no DHCP default route) in `.env` and run:

```bash
scripts/configure.sh
chmod +x scripts/n6.sh
sudo scripts/n6.sh install    # applies the N6 routing now and at every boot (free5gc-n6.service)
sudo scripts/n6.sh check      # pings UE_DNS from inside the UPF container: the path UEs use
```

[`n6.sh`](scripts/n6.sh) marks the connections the core's containers open towards the outside and routes only those through `N6_IF`. Everything else keeps the host's routing: the host's own traffic, and replies to the gNB and to API clients. After changing `N6_IF` or `N6_GW`, run `sudo scripts/n6.sh up`. `sudo scripts/n6.sh uninstall` removes the routing and the service.

### 3. Start

```bash
docker compose up -d
docker compose ps        # every service "Up", nrf "healthy"
```

The first start pulls a few GB of images.

### 4. Add subscribers

Register one subscriber per SIM with the TEP API of free5gc-em, `http://<host>:8080/tep-api/v1` (`<host>` is `API_BIND_IP`, or the VM's address when that is `0.0.0.0`):

```bash
curl -i -X POST http://<host>:8080/tep-api/v1/subscriber \
  -H 'Content-Type: application/json' -d '{
    "imsi": "001010000000001",
    "phoneNumber": "+306912345678",
    "permanentKeyValue": "8baf473f2f8fd09487cccbd7097c6862",
    "opcValue": "8e27b6af0e692e750f32667a3b14605d",
    "authenticationManagementField": "8000",
    "dataNetworks": [{"dnn": "internet", "sst": "1"}]
  }'
# HTTP/1.1 201 Created
# Location: http://<host>:8080/tep-api/v1/subscriber/6731f0c2a4b5c6d7e8f90123
```

- `imsi`, `permanentKeyValue` (K, 32 hex digits), `opcValue` (OPc, 32 hex digits) and `authenticationManagementField` (AMF, 4 hex digits, usually `8000`) come from your SIM provider. The IMSI must start with `MCC` and `MNC` from `.env`.
- `phoneNumber` is the number the CAMARA APIs find the subscriber by. Write it in international format; free5GC stores it as digits only, without the `+`.
- `dataNetworks` takes `DNN` and `SST` from `.env`. Leave out `sd`, because the slice has none.
- The subscriber is stored under the PLMN from `.env`, so there's no need to send `extensions.servingPlmnId`.

free5gc-em writes the same MongoDB documents as the WebUI, with its defaults: 5G-AKA, SQN `000000000023`, UE-AMBR 1 Gbps up and 2 Gbps down, 5QI 9. The new subscriber therefore also shows in the WebUI on port 5000, and one added there shows in TEP. An IMSI or phone number that already exists is rejected with a `409`. To check or change a subscriber:

```bash
curl -s http://<host>:8080/tep-api/v1/subscriber                       # list, with each subscriber's id
curl -s -X POST http://<host>:8080/tep-api/v1/subscriber/retrieve \
  -H 'Content-Type: application/json' -d '{"phoneNumber":"+306912345678"}'  # one subscriber, by phone number
curl -i -X PUT http://<host>:8080/tep-api/v1/subscriber/<id> ...       # replace (same body as the create)
curl -i -X DELETE http://<host>:8080/tep-api/v1/subscriber/<id>
```

The Swagger UI at `http://<host>:8080/` lets you try every operation from the page. TEP takes only OPc. If your provider gives OP instead, derive OPc from K and OP, or add that SIM in the WebUI (user `admin`, password `free5gc`: change it after the first login), which accepts OP.

### 5. Connect the gNB

Configure the gNB with:

- AMF address `N2_IP`, port 38412
- PLMN `MCC`/`MNC`, TAC (as a number: `000064` hex = 100), slice SST
- if the gNB sends NGAP or GTP-U from an address the VM would route elsewhere (e.g. separate N2/N3 networks), add host routes so the replies go back through the right interface

`docker logs -f amf` shows the gNB's `NG Setup` and every UE registration. See [TROUBLESHOOTING.md](TROUBLESHOOTING.md) if it doesn't connect.

### 6. Register the cells

Device Location Verification answers from the coverage area of the UE's serving cell. free5GC knows which cell a UE is in, but not where that cell is. Register each cell of the gNB with free5gc-em, giving its centre and a radius in metres:

```bash
curl -i -X POST http://<host>:8080/tep-api/v1/cell \
  -H 'Content-Type: application/json' -d '{
    "name": "site-a-cell-1",
    "plmn": {"mcc": "001", "mnc": "01"},
    "nci": "000000010",
    "center": {"lat": 37.9838, "lon": 23.7275},
    "radius": 500
  }'
# HTTP/1.1 201 Created
# Location: http://<host>:8080/tep-api/v1/cell/00101-000000010
```

- `plmn` is `MCC` and `MNC` from `.env`.
- `nci` is the cell's 36-bit NR Cell Identity in 9 hex digits. A cell's id is `MCCMNC-nci`, here `00101-000000010`.
- `center` and `radius` describe the area the cell covers: the antenna's position and roughly how far it reaches. Location Verification compares this circle with the area it is asked about, so a radius that is too large gives `PARTIAL` instead of `TRUE` or `FALSE`.

**Finding the NCI.** The simplest way is to let the core report it. With a UE connected through the cell, ask TEP where the UE is:

```bash
curl -s -X POST http://<host>:8080/tep-api/v1/subscriber/location \
  -H 'Content-Type: application/json' -d '{"phoneNumber":"+306912345678"}'
# {"cellId":"00101-000000010","lastUpdated":"…"}
```

The NCI is the part after the `-`. Until the cell is registered, the answer has no `center` or `radius`; once it is registered, they appear. You can also work the NCI out from the gNB's configuration: NCI = gNB ID × 2^(36 − gNB ID length) + cell ID. For example, gNB ID `1` with a 32-bit gNB ID length and cell ID `0` gives `0x000000010`.

Cells can be added at any time, for example for a new gNB. To list, change or remove them:

```bash
curl -s http://<host>:8080/tep-api/v1/cell
curl -i -X PUT http://<host>:8080/tep-api/v1/cell/00101-000000010 ...   # same body as the create
curl -i -X DELETE http://<host>:8080/tep-api/v1/cell/00101-000000010
```

## What's published

| Port | Service | |
|---|---|---|
| `N2_IP`:38412/sctp | AMF | NGAP from the gNB |
| `N3_IP`:2152/udp | UPF | GTP-U from the gNB |
| 5000 | WebUI | Subscribers, UE status |
| 2121, 2122 | WebUI | Billing (CDR) FTP, used by the CHF |
| 8080 | free5gc-em | TEP API, Swagger UI at `/` |
| **9090** | **CAMARA** | **Swagger UI for all CAMARA APIs, and the APIs themselves** |
| 9091, 9092, 9093 | CAMARA | Device Reachability Status, Device Roaming Status, Location Verification, each with its own Swagger UI |

The management ports are published on `API_BIND_IP`.

## CAMARA APIs

Open `http://<host>:9090` and pick an API at the top: every operation can be tried from the page. Or call them directly:

```bash
# Is the device reachable, and how?
curl -s -X POST http://<host>:9090/device-reachability-status/v1/retrieve \
  -H 'Content-Type: application/json' -d '{"device":{"phoneNumber":"+306912345678"}}'
# {"lastStatusTime":"…","reachable":true,"connectivity":["DATA"]}

# Is it roaming?
curl -s -X POST http://<host>:9090/device-roaming-status/v1/retrieve \
  -H 'Content-Type: application/json' -d '{"device":{"phoneNumber":"+306912345678"}}'
# {"lastStatusTime":"…","roaming":false}

# Is it within 2 km of this point?
curl -s -X POST http://<host>:9090/location-verification/v3/verify \
  -H 'Content-Type: application/json' \
  -d '{"device":{"phoneNumber":"+306912345678"},"area":{"areaType":"CIRCLE","center":{"latitude":37.9838,"longitude":23.7275},"radius":2000}}'
# {"verificationResult":"TRUE","lastLocationTime":"…"}
```

Notes:

- **Location Verification needs a connected UE.** free5GC reports a location only while the UE is connected: an idle UE gets `422 LOCATION_VERIFICATION.UNABLE_TO_LOCATE` until it sends data again. The answer compares the requested area with the coverage of the UE's cell, so the cell must be registered with free5gc-em with its centre and radius (see [Register the cells](#6-register-the-cells)).
- **Other camara-tep APIs aren't included**, because free5gc-em doesn't implement the TEP calls they need yet: SIM Swap and Device Swap (`/subscriber/swaps`), QoS Profiles (`/quality-profile`) and Quality-On-Demand (`/quality-profile`, `/3gpp-as-session-with-qos`).
- **No access tokens.** The APIs run with `AUTH_ENABLED=false`. camara-tep supports OAuth2 with Keycloak: see its README to turn it on.

## Operations

```bash
docker compose ps                         # status
docker compose logs -f --since 5m smf     # logs of one service
docker compose restart free5gc-smf        # restart one service (drops its sessions)
docker compose down                       # stop everything; subscribers stay in the dbdata volume
```

**Changing the configuration:** edit `.env`, or `templates/` and `config/` for settings that aren't in `.env`, then:

```bash
scripts/configure.sh
docker compose up -d --force-recreate
```

**Upgrading images:** the tags are pinned in `docker-compose.yaml` and can be overridden in `.env` (`FREE5GC_IMAGE_TAG`, `FREE5GC_EM_IMAGE_TAG`, `CAMARA_*_TAG`). A free5GC upgrade can need a different gtp5g (`sudo GTP5G_VERSION=v0.x.y scripts/prepare-host.sh` with the UPF stopped). After switching free5GC versions, check the NRF for stale profiles: see [TROUBLESHOOTING.md](TROUBLESHOOTING.md).

## Security

This is a lab and integration setup:

- **Nothing on the management ports asks for credentials**, except the WebUI. free5gc-em returns subscribers' **K and OPc** in plain text, and the CAMARA APIs reveal any subscriber's status and location. Set `API_BIND_IP` to a management address that only trusted hosts reach, or firewall ports 5000, 2121, 2122, 8080 and 9090–9093.
- **Change the WebUI's default password** after the first login.
- **The TLS certificates in `cert/` are the public test certificates of free5gc-compose.** The core's SBI runs over HTTP inside the Docker network, and the certificates only sign the NRF's OAuth2 tokens. Replace them before using this beyond a lab.

## Repository layout

```
docker-compose.yaml      every service; host addresses and ports from .env
.env.example             site settings, documented: copy to .env
templates/               AMF, AUSF, NRF, NSSF, SMF, UPF configuration with ${VARIABLES} from .env
config/                  the other NFs' configuration, and what configure.sh renders (git-ignored)
cert/                    test certificates (see Security); per-instance certificates created at runtime are git-ignored
camara/swagger-ui/       nginx and Swagger UI configuration for the shared CAMARA UI on port 9090
scripts/prepare-host.sh  Docker, gtp5g, kernel modules, forwarding (Ubuntu 20.04/22.04/24.04)
scripts/configure.sh     checks .env and renders config/ from templates/
scripts/n6.sh            routes UE traffic to the internet through N6_IF, and checks it (run with sudo)
TROUBLESHOOTING.md       gNB connection, data path, connection drops, MongoDB
```

## License

Licensed under the [Apache License, Version 2.0](LICENSE). Copyright 2026 P-NET New Generation Emerging Networks & Verticals Private Company.

This repository is derived from [free5gc-compose](https://github.com/free5gc/free5gc-compose) (Copyright 2019 Communication Service/Software Laboratory, National Chiao Tung University, Apache-2.0), and its shared Swagger UI is adapted from [camara-tep](https://github.com/p-NET-Emerging-Networks-Verticals/camara-tep). Each file changed from them carries a notice of the change, and [NOTICE](NOTICE) lists what was taken and how it was changed. The container images it runs, and the gtp5g kernel module (GPLv2) the preparation script builds, are under their own licenses, also listed in [NOTICE](NOTICE).
