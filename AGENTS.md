# unifi-monitoring

`check_unifi_devices.py` behandler enhetsstatus. `unifi-dashboard.html` viser resultatet. Bevar samsvar mellom feltene produsenten skriver og visningen leser.

## Arbeidsflyt

- Sjekk `git status` først og les relevante deler av `README.md`. Bevar andres lokale endringer.
- Hold hemmeligheter og reelle kundedata utenfor Git. Bruk lokale testdata som standard.
- Oppdater README når bruksmåten endres. Oppgi hvilke kontroller du kjørte og hva som gjenstår.

## Kontekst og sikkerhet

- Les kun filer og dokumentasjon relevante for oppgaven; unngå full repoanalyse med mindre det er nødvendig.
- Gjør små, målrettede endringer. Kjør relevante tester og utvid testdekningen ved behov.
- Unngå unødvendig kommandoutskrift og hold svar korte.
- Ikke rull ut eller endre produksjonssystemer eller nettverksutstyr uten eksplisitt godkjenning.
- Bevar Opsview/Nagios-status, exit-koder, perfdata og eksisterende JSON-format.

## Kontroll

Kjør `python3 -m py_compile check_unifi_devices.py unifimon_auth.py`. Kontroller visningen med syntetiske data for tomme siter, frakoblede enheter og flere kontrollere.
