# unifi-monitoring

`check_unifi_devices.py` behandler enhetsstatus. `unifi-dashboard.html` viser resultatet. Bevar samsvar mellom feltene produsenten skriver og visningen leser.

## Arbeidsflyt

- Les `README.md` og sjekk `git status` først. Bevar andres lokale endringer.
- Hold hemmeligheter og reelle kundedata utenfor Git. Bruk lokale testdata som standard.
- Oppdater README når bruksmåten endres. Oppgi hvilke kontroller du kjørte og hva som gjenstår.

## Kontroll

Kjør `python3 -m py_compile check_unifi_devices.py unifimon_auth.py`. Kontroller visningen med syntetiske data for tomme siter, frakoblede enheter og flere kontrollere.
