<!-- Modified by P-NET (2026) from TROUBLESHOOTING.md of free5gc-compose (https://github.com/free5gc/free5gc-compose,
     Apache-2.0): MongoDB commands fixed for mongo:4.4 and this project's volume name; sections from "UE registers"
     on added. See NOTICE. -->

# Troubleshooting

## Logs

Every network function logs to stdout:

```bash
docker logs -f amf            # or smf, upf, nrf, free5gc-em, camara-reachability, ...
docker compose logs -f --since 5m
```

Follow a UE's state changes in the AMF (registration, idle, resume, rejects):

```bash
docker logs -f --since 1s amf 2>&1 | grep --line-buffered -E \
  "Cause RadioNetwork|N2 Connection Release|New RanUe|Service Request|Service Accept|Service Reject|Registration Request|Registration Complete"
```

| Log lines | Meaning |
|---|---|
| `Cause RadioNetwork[20]`, then `N2 Connection Release` | The gNB's inactivity timer: the UE went idle. Normal |
| `New RanUe`, `Handle Service Request`, `Send Service Accept` | Idle to connected again, same PDU session and IP. Normal |
| `Cause RadioNetwork[21]` | The gNB lost the radio connection to the UE |
| `Service Reject`, then a `Registration Request` | The AMF didn't find the UE's context: it re-registers and gets a new PDU session and IP (see below) |

## The gNB can't connect (no NG Setup)

- `docker logs amf` should show `SCTP Accept from: <gNB address>`. If not:
  - `N2_IP` in `.env` must be the address the gNB is configured to reach, and `scripts/configure.sh` must have been run after changing it.
  - `lsmod | grep sctp`: the `sctp` module must be loaded (`scripts/prepare-host.sh` does it).
  - A host firewall must let 38412/sctp in from the gNB.
- `NG Setup Failure` or `Unknown PLMN`: `MCC`, `MNC` and `TAC` in `.env` must match the gNB's configuration. `TAC` is hex: TAC 100 is `000064`.
- The gNB sources NGAP from an address the VM routes elsewhere (e.g. a separate N2 network): add a host route to the gNB's address through the N2 interface. Docker's published port answers from `N2_IP`, and the replies must leave through the same network.

## UE registers, but no data

- `docker logs upf` must not show gtp5g errors. `cat /sys/module/gtp5g/version` must be **0.10.2** (UPF v4.3.0 needs gtp5g < 0.10.3).
- `N3_IP` must be the address the gNB sends GTP-U to (the SMF tells the gNB this address). Check with `tcpdump -ni any udp port 2152` on the host while the UE sends traffic.
- Uplink reaches the internet through the UPF's NAT, then Docker's: `sysctl net.ipv4.ip_forward` must be 1. `sudo scripts/n6.sh check` pings `UE_DNS` from inside the UPF container, which is the path UE traffic takes.
- **Several default routes** (`ip route show default`, one per DHCP interface): the UE's traffic leaves by the first one, which may not reach the internet. The symptom is the UE's TCP SYNs leaving and no SYN-ACKs coming back. See `sudo tcpdump -ni any 'tcp[tcpflags] & tcp-syn != 0'` and `ip route get 8.8.8.8 from 10.100.200.2 iif br-free5gc`. Set `N6_IF` to an interface with internet access and run `sudo scripts/n6.sh install` (see [N6 in the README](README.md#n6-internet-access-for-ues)).
- Don't route the whole Docker network with a rule like `ip rule add from 10.100.200.0/24 lookup <table>`. The AMF and UPF are in that network, so their replies to the gNB would follow it too: the gNB loses N2 (`SCTP_COMM_LOST` in the AMF log) and downlink. `n6.sh` routes only connections the containers open.
- `DNN` in `.env` must match the APN/DNN the UE asks for, and the subscriber's data network in the WebUI.

## Connection drops: `Service Reject` after the UE went idle

Look at the time between `Cause RadioNetwork[20]` and `Send UE Context Release Command` in the AMF log. It should be milliseconds. Seconds mean the SMF is backlogged: the UE comes back before the old release is done, and the AMF (v4.3.0) loses its context in the race, forcing a full re-registration.

The usual cause is usage reporting: the SMF's `urrThreshold` (bytes) makes the UPF report usage every that many bytes, and each report costs the SMF a charging round trip to the CHF. The upstream value `1000` swamps the SMF with any real traffic. This repository sets `100000000` (100 MB) in `templates/smfcfg.yaml`. `docker logs smf | grep -c 'Charging Data Request\[Update\]'` shows how busy it is.

## Connection drops while connected (radio link failure)

`Service Reject` or `Registration Request` with no idle release before it, and `Cause RadioNetwork[21]` for the old connection, mean the UE lost the radio link and reconnected. This is on the radio side; check the gNB's logs for RRC re-establishment (`rrcReestablishmentRequest`, cause `otherFailure`) and its per-UE radio statistics.

## An NF fails at start: `unsupported scheme[]`, or duplicate NFs in the NRF

After switching image versions, the NRF's database can hold profiles of NF instances that no longer exist. List them, delete the stale ones, and restart the NFs:

```bash
docker exec mongodb mongo free5gc --quiet --eval \
  'db.NfProfile.find({}, {nfType: 1, nfInstanceId: 1, ipv4Addresses: 1, _id: 0}).forEach(printjson)'
```

## Location Verification answers `UNABLE_TO_LOCATE`

free5GC's AMF reports a location only for a UE that is **connected**. An idle UE has none until it sends data again. Device Reachability Status still reports it as reachable.

## Drop data from DB

```bash
docker exec -it mongodb mongo free5gc
> db.dropDatabase()
> exit
```

## MongoDB doesn't start: `WT_ERROR: non-specific WiredTiger error`

The NRF then logs `server selection error ... lookup db on 127.0.0.11:53: server misbehaving`, and MongoDB:

```
E STORAGE  [initandlisten] WiredTiger error (-31802) ... unable to read root page from file:WiredTiger.wt: WT_ERROR: non-specific WiredTiger error
...
I CONTROL  [initandlisten] shutting down with code:100
```

The database volume is corrupt. Removing it **deletes every subscriber**:

```bash
docker compose rm -sf db
docker volume ls | grep dbdata             # <project>_dbdata, e.g. free5gc-core-camara_dbdata
docker volume rm free5gc-core-camara_dbdata
docker compose up -d
```

This stack stays on MongoDB 4.4 on purpose: 5.0 and later need a CPU with AVX, which many VMs don't expose (`grep -c avx /proc/cpuinfo`).
