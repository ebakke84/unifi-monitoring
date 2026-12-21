# unifi-monitoring

Overvåker UniFi-switcher og -aksesspunkter på alle siter på én eller flere UniFi OS-controllere.

`check_unifi_devices.py` henter status for alle enheter fra controlleren og gir resultatet ut på opptil tre måter:

| Bruk | Hvordan | Til |
| --- | --- | --- |
| **Opsview / Nagios** | alltid | Statuslinje, detaljlinjer, perfdata og exit-kode, til varsling |
| **Samleside** | `--json FIL` | JSON per controller, som `unifi-dashboard.html` viser samlet på storskjerm |
| **Statusside for én controller** | `--html FIL` | Ferdig HTML-side for én controller |

Scriptet bruker bare Python-standardbiblioteket (3.8 eller nyere) og ingen ekstra pakker.

**Drift, endringer og feilsøking:** se [docs/drift-og-feilsoking.md](docs/drift-og-feilsoking.md).

## Filer

| Fil | Innhold |
| --- | --- |
| `check_unifi_devices.py` | Sjekken: Nagios-plugin for Opsview og cron |
| `unifi-dashboard.html` | Samleside for storskjerm. Leser `unifi-ctrl1.json` til `unifi-ctrl3.json` |
| `examples/cron.d-unifimon` | Cron-oppsett for tre controllere |
| `examples/nginx-unifi.conf` | nginx-oppsett for samlesiden |
| `install.sh` | Installerer samlesiden på en ny server (systemd, nginx, sikkerhet) |
| `docs/drift-og-feilsoking.md` | Legge til og endre controllere, justere intervall, passord, feilsøking |
| `unifimon_auth.py` | Innlogging med skjema for samlesiden (brukes av `install.sh`) |

## Status og varsling

| UniFi-tilstand | Status |
| --- | --- |
| CONNECTED | OK |
| UPGRADING, PROVISIONING, ADOPTING, PENDING_ADOPTION, HEARTBEAT_MISSED | WARNING (overgang) |
| DISCONNECTED, ADOPTION_FAILED, ISOLATED, nede kortere enn `--fresh` (30 min) | CRITICAL (ny feil) |
| Samme tilstander, nede lenger enn `--fresh` | WARNING (kjent feil) |
| Navn treffer `--ignore`, eller enheten er Disabled i UniFi | hoppes over |

Opsview varsler bare når status endrer seg. Fordi kjente feil går ned til WARNING, gir en ny feil på en annen site alltid CRITICAL og nytt varsel.

Hvor lenge en enhet har vært nede, er det lengste av tiden siden `last_seen` fra controlleren og tiden scriptet selv har sett den nede. Scriptet lagrer det i `/var/tmp` (`/var/lib/unifimon` med `install.sh`), i én fil per controller og Linux-bruker.

Output følger Nagios-formatet: statuslinje, detaljlinjer, og perfdata sist på en egen linje etter `|`, med hver metrikk som `navn=verdi;warn;crit;min;max`.

## Forutsetning: tjenestebruker i UniFi

Lag en lokal bruker `svc-monitoring` på **hver** controller:
1. Gå til **Admins & Users → Add New Person**.
2. Velg **Custom** under rettigheter.
3. Sett **Management & People** til **None** og **Network** til **View Only**.

Scriptet bruker brukernavn og passord, ikke API-nøkkel, fordi bare Owner-kontoen kan lage API-nøkler.

## Bruk med Opsview (Secure Args)

Pluginen støtter [Opsview Secure Arguments](https://docs.itrsgroup.com/docs/opsview/cloud/configuration/secure-arguments/index.html#use-secure-args-scripts). Startes den uten argumenter, leser den `{"cmd": [...]}` fra stdin. Passordet havner da verken i prosesslisten eller på disk.

1. **Pluginen:** gå til Configuration → Monitoring Plugins → Import, last opp `check_unifi_devices.py` og velg Execution Style **Secure Args**.
2. **Variabelen `UNIFI`:**

   | Felt | Innhold |
   | --- | --- |
   | Arg1 | Brukernavn (`svc-monitoring`) |
   | Arg2 | Passord, **kryptert** |
   | Arg3 | Port (`11443`) |

3. **Service checken** `UniFi Devices`: check interval 1 min, retry 1 min, max check attempts 2. Argumenter:
   ```
   -H %HOSTADDRESS%:%UNIFI:3% -u '%UNIFI:1%' -p '%UNIFI:2%' -s all --fresh 30 --ignore '^(STAGED|SPARE|DECOM|RMA)-' --insecure
   ```
4. **Hostene:** én host per controller, med host template `UniFi Controller` og variabelen `UNIFI`. Sett passordet per host med Override Password.
5. **Notifikasjoner:** slå på Critical, Unknown og Recovery, **ikke Warning**. Ta med `$SERVICEOUTPUT$` og `$LONGSERVICEOUTPUT$` i varslingsmetoden.

Test på collectoren som `opsview`-brukeren:
```bash
./check_unifi_devices.py <<< $(ov_cmd_split -H <ctrl1>:11443 -u svc-monitoring -p '<passord>' --insecure -s all)
```

## Installasjon av samlesiden på en ny server (anbefalt)

`install.sh` setter opp samlesiden uten Opsview på Ubuntu 22.04+ eller Debian 12+, etter prinsippet om minst mulig rettigheter:

- **Bruker:** egen systembruker `unifimon`, uten skall og uten hjemmemappe.
- **Filer:** script og samleside eies av root, så tjenesten kan ikke endre dem.
- **Passord:** ligger i `/etc/unifimon/controllers/<navn>.pw` (root 600) og gis til tjenesten med systemd `LoadCredential`. Passordet står aldri på en kommandolinje.
- **Kjøring:** systemd-timer i stedet for cron, standard hvert minutt (`--interval` ved installasjon, `install.sh interval` senere: 1, 2, 3, 5, 10, 15 eller 30 minutter), med sandkasse: `ProtectSystem=strict`, `NoNewPrivileges`, ingen capabilities og systemkall-filter. `systemd-analyze security` gir 1.4 (OK).
- **nginx:** eget nettsted med IP-begrensning, sikkerhetsheadere (CSP m.m.), bare GET (og POST til innloggingen) og bare `index.html` og `data/*.json`. TLS kan velges med selvsignert eller eget sertifikat. Siden kan dele port 80 eller 443 med andre nettsteder når den har eget vertsnavn.
- **Innlogging med skjema på siden** (`unifimon_auth.py`, ingen nettleser-popup):
  - passord lagret som scrypt-hash
  - signert økt-cookie (HttpOnly, SameSite=Strict, Secure ved HTTPS) som varer 30 dager, så TV-en slipper å logge inn hver dag
  - sperre etter 5 feilede forsøk per IP på 5 minutter
  - tjenesten kjører som `DynamicUser` og når bare localhost
- **Delt server:** andre nettsteder og eksisterende pakker røres ikke, og nginx-oppsettet testes og rulles tilbake ved feil.
- **Controllere:** innloggingen mot hver controller testes før noe lagres.

```bash
git clone https://github.com/ebakke84/unifi-monitoring && cd unifi-monitoring
sudo ./install.sh --check                       # bare kontroller og plan
sudo ./install.sh --self-signed --allow 10.20.0.0/16   # installer
sudo ./install.sh --port 80 --server-name unifi.firma.no --allow 10.20.0.0/16   # på port 80 med eget vertsnavn, sammen med andre nettsteder
sudo ./install.sh add                           # flere controllere
sudo ./install.sh list                          # status per controller
sudo ./install.sh interval 5                    # spør controllerne hvert 5. minutt (standard 1)
sudo ./install.sh update                        # etter git pull
sudo ./install.sh remove ctrl2 | uninstall [--purge]
```

Innloggingspassordet til siden lages automatisk og vises én gang på slutten. Logg: `journalctl -u 'unifimon@*'` og `journalctl -u unifimon-auth`.

### Passord

| Hva | Kommando |
| --- | --- |
| Nytt passord for en controller (testes før lagring) | `sudo ./install.sh passwd ctrl1` |
| Nytt passord for innlogging på siden, eller ny bruker | `sudo ./install.sh web-passwd [bruker]` (tomt passord gir et tilfeldig) |
| Vis eller slett brukere | `sudo ./install.sh web-users` / `sudo ./install.sh web-del bruker` |
| Logg ut alle (f.eks. ved mistanke om misbruk) | `sudo ./install.sh web-logout-all` |

Når en bruker får nytt passord, logges den brukerens gamle økter ut. Passordene til controllerne ligger i `/etc/unifimon/controllers/<navn>.pw` (root 600). Brukerne for siden ligger som scrypt-hasher i `/etc/unifimon/web-users` (root 600).

## Bruk med cron og samlesiden (manuelt)

```bash
sudo useradd -r -s /usr/sbin/nologin unifimon
sudo mkdir -p /opt/unifimon /var/www/unifi
sudo cp check_unifi_devices.py /opt/unifimon/ && sudo chmod 755 /opt/unifimon/check_unifi_devices.py
sudo cp unifi-dashboard.html /var/www/unifi/index.html
sudo chown unifimon: /var/www/unifi

# passordfil per controller (mellomrom først = ikke i shell-historikken)
 echo 'passord' | sudo tee /opt/unifimon/ctrl1.pw >/dev/null
sudo chown unifimon: /opt/unifimon/*.pw && sudo chmod 600 /opt/unifimon/*.pw

# cron og nginx: se examples/
sudo cp examples/cron.d-unifimon /etc/cron.d/unifimon && sudo chmod 644 /etc/cron.d/unifimon
```

Bytt ut `<ctrl1>` til `<ctrl3>` i cron-filen.

Samlesiden må serveres via en webserver, for `fetch()` virker ikke fra `file://`. Siden henter data hvert 30. sekund, og en controller som ikke har oppdatert på 3 min vises som utdatert (med `install.sh`: tre ganger intervallet, minst 3 min). Visningsnavn og filnavn endrer du i `SOURCES` i `index.html`, eller i URL-en med `?src=…&names=…&title=…`.

Siden viser enhetsnavn og interne IP-er, så hold den bak IP-begrensning eller innlogging.

### Samlesiden på storskjerm

- **Hendelseslogg (venstre kolonne):** når enheter gikk ned og kom opp igjen, med nedetid, de siste 24 timene og nyeste øverst. Hendelser fra de siste 10 minuttene er uthevet. Scriptet lagrer hendelsene i state-mappen (7 dager eller 300 hendelser per controller). Første kjøring logger ikke feil som finnes fra før.
- **Kiosk-modus:** siden bytter mellom **Nye feil**, **Kjente feil** og **Oversikt** hvert 15. sekund, og hopper over sider uten innhold. Klikk på en side for å holde den i 60 sekunder.
- **Ny feil:** skjermen blinker rødt, og siden går til **Nye feil** og blir der i 60 sekunder.
- **Innstillinger:** knappen øverst til høyre styrer hvor ofte siden henter data, sidebytte og lyd. Valgene lagres i nettleseren og gjelder bare den skjermen. Hvor ofte serveren spør controllerne styres med `sudo ./install.sh interval`, ikke av nettsiden.
- **URL-valg** (går foran lagrede innstillinger når siden lastes):

  | Valg | Virkning |
  | --- | --- |
  | `?kiosk=0` | Ingen automatisk sidebytte |
  | `?rotate=20` | Sekunder per side |
  | `?refresh=60` | Sekunder mellom hver henting av data (minst 10) |
  | `?sound=1` | Viser knappen «Slå på lyd». Den må trykkes én gang fordi nettleseren krever det, og deretter piper siden ved ny feil |
  | `?title=NOC` | Egen tittel |

## Test fra terminalen

```bash
./check_unifi_devices.py -H <ctrl1>:11443 -u svc-monitoring --insecure --list-sites   # spør etter passord
./check_unifi_devices.py -H <ctrl1>:11443 -u svc-monitoring -P ctrl1.pw --insecure -s all -v
./check_unifi_devices.py ... --debug          # rådata per enhet som ikke er online (kun terminal)
./check_unifi_devices.py ... --fresh 1        # se overgangen ny → kjent feil uten å vente 30 min
```

Exit-koder: 0 OK, 1 WARNING, 2 CRITICAL, 3 UNKNOWN.

## Navnestandard for enheter som er nede med vilje

| Prefiks | Når |
| --- | --- |
| `STAGED-` | Adoptert og klar, venter på montering |
| `SPARE-` | Reserveenhet på lager |
| `DECOM-` | Tatt ned, skal fjernes fra controlleren |
| `RMA-` | Kjent feil, venter på bytte eller tekniker |

`--ignore '^(STAGED|SPARE|DECOM|RMA)-'` hopper over disse enhetene. Fjern prefikset når enheten er montert eller reparert.

## Parametre

| Parameter | Beskrivelse |
| --- | --- |
| `-H host:port` | Controller, f.eks. `unifi.firma.no:11443` |
| `-u bruker` | Lokal admin (`svc-monitoring`) |
| `-p passord` | Bare med Secure Args (stdin). På en vanlig kommandolinje vises passordet i prosesslisten |
| `-P fil` | Passordfil, første linje (cron) |
| `--password-env NAVN` | Miljøvariabel med passord (standard `UNIFI_PASSWORD`) |
| `-s site \| all` | Site-beskrivelse, kortnavn, id eller `all` (standard) |
| `--fresh MIN` | Minutter før en offline enhet regnes som kjent (standard 30, 0 = alltid CRITICAL) |
| `--ignore REGEX` | Hopp over enheter med navn som matcher |
| `--json FIL` / `--html FIL` | Skriv status for samlesiden / statusside for én controller |
| `--html-title TEKST` | Tittel på HTML-siden og navn i JSON |
| `--state-dir DIR` | Hvor nedetid huskes (standard `/var/tmp`) |
| `--list-sites`, `-v`, `--site-perf`, `--debug` | Vis siter, vis alle siter, perfdata per site, rådata |
| `--insecure`, `--timeout SEK` | Ikke verifiser TLS-sertifikat, HTTP-timeout (standard 15) |
