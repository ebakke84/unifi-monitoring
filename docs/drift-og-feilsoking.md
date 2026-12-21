# Drift og feilsøking

Gjelder samlesiden installert med `install.sh`. Feilsøking for Opsview står nederst.
Kjør kommandoene fra mappen med repoet, for eksempel `/root/src/unifi-monitoring`.

## Vanlige oppgaver

| Oppgave | Kommando |
| --- | --- |
| Se status for alle controllere | `sudo ./install.sh list` |
| Legge til en controller | `sudo ./install.sh add` |
| Fjerne en controller | `sudo ./install.sh remove ctrl2` |
| Endre hvor ofte controllerne spørres | `sudo ./install.sh interval 5` |
| Oppdatere til siste versjon | `git pull && sudo ./install.sh update` |
| Alle kommandoer og valg | `./install.sh --help` |

Nye **siter** på en controller kommer med automatisk.

### Legge til en controller

1. Lag brukeren `svc-monitoring` på controlleren (se README).
2. Kjør `sudo ./install.sh add` og svar på spørsmålene. Trykk Enter for å godta forslaget i klammer.

| Spørsmål | Svar |
| --- | --- |
| Kortnavn | Brukes i filnavn: små bokstaver, tall og bindestrek, f.eks. `ctrl4` |
| Visningsnavn | Navnet som vises på samlesiden |
| Adresse | `unifi4.firma.no:11443` |
| Selvsignert sertifikat | `j` bare hvis controlleren ikke har gyldig sertifikat |
| Ignorer enheter | Regex for enheter som er nede med vilje. `-` betyr ingen |
| Minutter før kjent | Hvor lenge en feil vises som NY |

Innloggingen testes før noe lagres. Last samlesiden på nytt i nettleseren for å se den nye controlleren.

### Endre en controller

Innstillingene ligger i `/etc/unifimon/controllers/<navn>.env`:

```bash
sudo nano /etc/unifimon/controllers/ctrl1.env
sudo ./install.sh update        # trengs for nytt visningsnavn (TITLE)
```

`HOST`, `USERNAME`, `IGNORE`, `FRESH` og `INSECURE` (tom eller `--insecure`) gjelder fra neste kjøring. Behold de enkle anførselstegnene.

### Justere intervall

To intervaller er uavhengige av hverandre:

| Hva | Hvor | Standard |
| --- | --- | --- |
| Serveren spør controllerne | `sudo ./install.sh interval [MIN]` (1, 2, 3, 5, 10, 15 eller 30) | 1 minutt |
| Nettsiden leser resultatet | Innstillingsknappen øverst til høyre, per nettleser | 30 sekunder |

Nettsiden kan ikke vise ferskere data enn serveren har hentet. Grensen for «utdatert» settes automatisk til tre ganger serverintervallet, minst 3 minutter.

### Endre port, nett, vertsnavn eller TLS

Kjør installasjonen på nytt med det som skal endres. Resten huskes, og controllere og passord beholdes.

```bash
sudo ./install.sh --allow 192.168.0.0/16 --allow 10.20.0.0/16   # erstatter hele listen
sudo ./install.sh --port 443 --tls-cert /sti/fullchain.pem --tls-key /sti/privkey.pem
sudo ./install.sh --no-auth      # bare IP-begrensning. --auth slår innlogging på igjen
```

### Passord

| Oppgave | Kommando |
| --- | --- |
| Nytt passord for en controller | `sudo ./install.sh passwd ctrl1` |
| Nytt passord på siden (også når det er glemt) | `sudo ./install.sh web-passwd` |
| Ny bruker på siden | `sudo ./install.sh web-passwd tv` |
| Vis / slett bruker | `sudo ./install.sh web-users` / `web-del tv` |
| Logg ut alle | `sudo ./install.sh web-logout-all` |

## Hvor ting ligger

| Sti | Innhold |
| --- | --- |
| `/etc/unifimon/install.conf` | Port, nett, vertsnavn, TLS og intervall |
| `/etc/unifimon/controllers/` | `<navn>.env` (innstillinger) og `<navn>.pw` (passord) |
| `/etc/unifimon/web-users`, `web-secret` | Brukere på siden (scrypt) og nøkkel for økter |
| `/opt/unifimon/` | Skriptene som kjøres |
| `/var/www/unifimon/` | `index.html` og `data/<navn>.json` |
| `/var/lib/unifimon/` | Nedetid og hendelseslogg |
| `/etc/systemd/system/unifimon*` | Tjenester og timer |
| `/etc/nginx/sites-available/unifimon` | nginx-oppsettet |

`index.html`, systemd-filene og nginx-filen skrives på nytt av `update`. Endringer gjort for hånd der går tapt.

**Ta kopi av** `/etc/unifimon/`. Den inneholder passord i klartekst, så lagre kopien trygt.

## Feilsøking

Start her:

```bash
sudo ./install.sh list                                   # status og alder per controller
systemctl list-timers 'unifimon@*'                       # når kjører den neste gang?
sudo journalctl -u 'unifimon@*' --since -15min           # henting fra controllerne
sudo journalctl -u unifimon-auth --since -15min          # innlogging
sudo tail /var/log/nginx/error.log
```

Feilmeldingen fra siste henting ligger i JSON-filen, ikke i journalen:

```bash
sudo grep -o '"headline": "[^"]*"' /var/www/unifimon/data/ctrl1.json
```

Hent på nytt med en gang, uten å vente på timeren:

```bash
sudo systemctl start unifimon@ctrl1.service
```

Kjør sjekken for hånd med rådata for alle enheter som ikke er online:

```bash
sudo /opt/unifimon/check_unifi_devices.py -H unifi1.firma.no:11443 -u svc-monitoring \
  -P /etc/unifimon/controllers/ctrl1.pw -s all --state-dir /tmp --debug
```

Legg til `--insecure` hvis controlleren har selvsignert sertifikat.

### Controller og data

| Symptom | Årsak og løsning |
| --- | --- |
| `login failed (HTTP 401/403)` | Feil passord, eller brukeren mangler på den controlleren. `sudo ./install.sh passwd ctrl1` |
| `login rate-limited (HTTP 429)` | For mange innlogginger. Øk intervallet: `sudo ./install.sh interval 5` |
| `cannot reach …` | Sjekk DNS, brannmur og port: `curl -vk https://unifi1.firma.no:11443/` |
| `CERTIFICATE_VERIFY_FAILED` | Selvsignert eller utløpt sertifikat. Sett `INSECURE='--insecure'` i `.env`-filen, eller forny sertifikatet |
| `no devices found` | Brukeren mangler View Only på Network, eller `IGNORE` treffer alle enheter |
| Controlleren er «utdatert» | Timeren kjører ikke. Sjekk `list-timers` og journalen, og kjør `sudo ./install.sh update` |
| Tjenesten feiler med `status=243/CREDENTIALS` | Passordfilen mangler. `sudo ./install.sh passwd ctrl1` |
| Mange feil vises som NY samtidig | Normalt de første 30 minuttene etter installasjon, for enheter uten `last_seen` |
| En enhet mangler på siden | Den er online, er satt til Disabled i UniFi, eller navnet treffer `IGNORE` |
| Nytt intervall virker ikke | Et eget tillegg overstyrer. `systemctl cat unifimon@ctrl1.timer` viser det, og `sudo ./install.sh interval` tilbyr å fjerne det |

### Nettside og innlogging

| Symptom | Årsak og løsning |
| --- | --- |
| 403 Forbidden | IP-adressen er ikke i de tillatte nettene. Se `--allow` over |
| 500 eller 502 | Innloggingstjenesten er nede. `sudo systemctl restart unifimon-auth`, og se journalen |
| Et annet nettsted vises | Vertsnavnet stemmer ikke med `--server-name`, eller DNS peker feil |
| «For mange forsøk» | Sperret i 5 minutter etter 5 feil. `sudo systemctl restart unifimon-auth` nullstiller |
| Kastes tilbake til innlogging | Økten er utløpt (30 dager), passordet er byttet, eller nettleseren sletter informasjonskapsler |
| Gammel versjon av siden | Tving ny lasting: Ctrl+Shift+R (Mac: Cmd+Shift+R) |
| Ingen lyd ved ny feil | Trykk «Slå på lyd» én gang etter at nettleseren er startet |

### Installasjonen stopper

| Melding | Løsning |
| --- | --- |
| `eksisterende nginx-oppsett er ugyldig` | Kjør `sudo nginx -t` og rett feilen den viser |
| `port 80 brukes allerede av nginx` | Oppgi eget vertsnavn: `--server-name unifi.firma.no` |
| `vertsnavnet … brukes allerede av` | Fjern lenken til det gamle nettstedet i `/etc/nginx/sites-enabled/` og last nginx på nytt |
| `port 8099 … er i bruk` | Sett `AUTH_LISTEN=127.0.0.1:8098` i `/etc/unifimon/install.conf` og kjør på nytt |

### Gå tilbake til en eldre versjon

```bash
git log --oneline                # finn versjonen
git checkout <commit>
sudo ./install.sh update
git checkout main                # tilbake til siste versjon
```

## Feilsøking for Opsview

| Symptom | Årsak og løsning |
| --- | --- |
| `the following arguments are required` | Execution Style er ikke satt til **Secure Args**, eller service checken mangler argumenter |
| `could not parse secure args from stdin` | Test med `ov_cmd_split` på collectoren (se README) |
| `no password` | `%UNIFI:2%` er tom. Sett passordet på hosten med Override Password |
| Varsel når en feil blir kjent etter 30 min | Slå av Warning i notification options |
| `python3: not found` | Endre første linje i skriptet til `#!/usr/bin/python3` og importer på nytt |
| Sjekken går ikke tilbake til OK | Kjente feil gir WARNING. Gi enheter som er nede med vilje et prefiks, f.eks. `RMA-` |

## Avinstallere

```bash
sudo ./install.sh uninstall            # beholder innstillinger og passord
sudo ./install.sh uninstall --purge    # sletter alt
```
