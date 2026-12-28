**Slovenčina** · [Čeština](report.cs.md) · [English](report.en.md)

# Bezheslová mTLS replikácia v MariaDB Galera Cluster

Rastislav Vojtuš · 27. 12. 2026

## Úvod

Heslá v konfiguračných súboroch a nešifrovaný prenos medzi uzlami sa v MariaDB Galera Cluster dajú odstrániť bez úprav aplikácie či databázy. Práca to ukazuje na trojuzlovom klastri MariaDB 12.3.4 v Docker Compose.

Riešenie spája dva mechanizmy:

- lokálnu autentifikáciu cez Unix socket, kde identitu procesu potvrdzuje jadro operačného systému (`SO_PEERCRED`),
- obojstrannú autentifikáciu X.509 certifikátmi (mTLS) pre replikáciu aj prenos celých databázových snímok (SST).

Súčasťou je zhodnotenie prevádzkovej ceny: správa životného cyklu certifikátov, výkonnostná réžia a riziko výpadku pri expirácii.

## Architektúra riešenia

Klaster tvoria tri uzly a dve oddelené certifikačné autority: `db-ca` pre SQL pripojenia a `cluster-ca` pre komunikáciu medzi uzlami.

| Spojenie | Port | Overenie identity | Dôveryhodná CA |
| --- | --- | --- | --- |
| Aplikácia → uzol | TCP 3306 | klientsky certifikát | `db-ca` |
| Replikácia (write-set) | TCP 4567 | mTLS | `cluster-ca` |
| Inkrementálny prenos (IST) | TCP 4568 | mTLS | `cluster-ca` |
| Úplný prenos (SST) | TCP 4444 | mTLS | `cluster-ca` |
| SST nástroj → lokálny server | Unix socket | identita OS používateľa | jadro OS |
| Správa (`root`), healthcheck | Unix socket | identita OS používateľa | jadro OS |

Dve autority sú nutné, pretože Galera nemá zoznam povolených uzlov. Prijme každého, koho certifikát vedie k dôveryhodnej CA. Test potvrdil, že klientsky certifikát podpísaný `db-ca` je na porte 4567 odmietnutý chybou `unknown ca`.

## Lokálna autentifikácia cez Unix socket

Pri pripojení cez Unix socket server nepýta heslo, ale zistí od jadra, ktorý používateľ operačného systému je na druhej strane (`SO_PEERCRED`). Túto informáciu klient nevie sfalšovať. V MariaDB to robí plugin `unix_socket`.

```sql
ALTER USER root@localhost IDENTIFIED VIA unix_socket;
CREATE USER mysql@localhost IDENTIFIED VIA unix_socket;
GRANT RELOAD, PROCESS, LOCK TABLES, BINLOG MONITOR, REPLICA MONITOR ON *.* TO mysql@localhost;
```

| Používateľ OS v kontajneri | Prihlásenie ako | Výsledok |
| --- | --- | --- |
| `root` | `root` | povolené |
| `mysql` | `root` | ERROR 1698, odmietnuté |
| `mysql` | `mysql` | povolené, len práva pre zálohovanie |
| `nobody` | `mysql` | ERROR 1698, odmietnuté |

Účet `mysql@localhost` používa nástroj `mariabackup` počas SST, takže preň neexistuje heslo, ktoré by sa dalo uložiť alebo ukradnúť. Dôsledok: kto získa v kontajneri OS účet `root`, má plný prístup k databáze.

## mTLS pre replikáciu, IST a SST

Replikácia a IST sa šifrujú voľbami Galery, SST má vlastnú konfiguráciu v sekcii `[sst]`.

```ini
[mariadbd]
wsrep_provider_options = "socket.ssl=yes;socket.ssl_ca=/certs/cluster-ca.pem;socket.ssl_cert=/certs/cluster.pem;socket.ssl_key=/certs/cluster.key"
wsrep_sst_method       = mariabackup
wsrep_sst_auth         = "mysql:"

[sst]
encrypt  = 3
ssl-mode = VERIFY_IDENTITY
tca      = /certs/cluster-ca.pem
tcert    = /certs/cluster.pem
tkey     = /certs/cluster.key
```

Pri testovaní sa ukázali dve nástrahy (overené na 11.8.10 aj 12.3.4):

- Voľby `ssl-ca`, `ssl-cert`, `ssl-key` zo sekcie `[mariadbd]` prebijú rovnomenné voľby v `[sst]`. SST potom použije certifikát SQL servera a zlyhá. Pomáhajú staršie názvy `tca`, `tcert`, `tkey`.
- Ak `wsrep_sst_auth` ostane prázdne, server pre SST vytvorí dočasného používateľa s heslom. Hodnota `"mysql:"` namiesto toho použije účet viazaný na Unix socket.

## Dôkaz šifrovania na sieti

Bez TLS je vložený testovací reťazec čitateľný v replikácii, IST aj SST. S TLS sa v zachytenej prevádzke nenachádza ani raz.

| Kanál | Bez TLS: počet nálezov | S TLS: počet nálezov |
| --- | --- | --- |
| Replikácia (4567) | 2 | 0 |
| SST (4444) | 1 | 0 |
| IST (4568) | 2 | 0 |

Postup: do tabuľky sa vloží reťazec `TOPSECRET-4111-1111`, uzol `galera3` sa zmaže a pripojí nanovo, potom sa vloží druhý riadok. Sieťová prevádzka uzla sa zachytí do súboru pcap (otvoriteľný vo Wiresharku) a prehľadá sa po jednotlivých TCP tokoch. Skript: `experiments/encryption.sh`.

## Životný cyklus certifikátov

Expirácia klaster nezastaví okamžite. Prejaví sa až pri najbližšom novom spojení, teda často pri reštarte alebo výpadku, keď je klaster najzraniteľnejší.

### Expirácia certifikátov uzlov (`cluster-ca`)

| Situácia po expirácii | Pozorované správanie |
| --- | --- |
| Bežiaci klaster | 3 uzly ostali spojené, zápis aj čítanie fungovali, healthcheck hlásil `healthy` |
| Reštart jedného uzla | uzol sa nepripojil (`certificate has expired`), klaster pokračoval s 2 uzlami |
| Zastavenie a spustenie klastra | naštartoval len prvý uzol, ďalšie dva sa nepripojili |
| Po vydaní nových certifikátov | klaster sa vrátil na 3 uzly |

### Expirácia certifikátov SQL (`db-ca`)

- Nové pripojenia zlyhali s chybou `certificate has expired`. Už otvorené spojenie fungovalo ďalej.
- Zlyhal aj lokálny `root` cez Unix socket, lebo klient aj tam nadväzuje TLS a overuje certifikát. Pomôže prepínač `--skip-ssl`.
- Healthcheck označil všetky uzly ako `unhealthy`, hoci klaster mal stále 3 uzly.
- Po obnovení certifikátu servera a príkaze `FLUSH SSL` bolo treba ešte nový klientsky certifikát.

### Rotácia bez výpadku

Príkaz `FLUSH SSL` načíta nové certifikáty pre SQL aj pre Galeru bez reštartu. Počas celej rotácie vrátane výmeny oboch CA prebehlo 340 zápisov a žiadny nezlyhal (klient pri reštarte prepol na iný uzol).

1. Uzly (a klienti) začnú dôverovať starej aj novej CA.
2. Nová CA vydá nové certifikáty a tie sa načítajú.
3. Stará CA sa zo zoznamu dôveryhodných odstráni.
4. Uzly sa po jednom reštartujú.

> ⚠️ `FLUSH SSL` novú CA do Galery pridá, ale odstránenú neodoberie. Certifikát uzla zo starej CA bol na porte 4567 prijatý až do reštartu uzla. Pri kompromitácii CA preto samotné `FLUSH SSL` nestačí.

Výmena `db-ca` má ďalšiu komplikáciu: `REQUIRE ISSUER` pripúšťa len jednu autoritu. Počas prechodu treba obmedzenie dočasne zúžiť na `SUBJECT` a potom doplniť nového vydavateľa.

Skripty: `experiments/expiry.sh`, `experiments/rotation.sh`.

## Výkonnostná réžia

Výrazne sa predražilo len nadväzovanie nového SQL spojenia: z 0,40 ms na 3,91 ms. Priepustnosť zápisu a SST sa zmenili o jednotky percent.

| Meranie (medián z 3 behov, rozsah v zátvorke) | Bez TLS | S TLS | Rozdiel |
| --- | --- | --- | --- |
| Nové spojenie, ms | 0,401 (0,396–0,404) | 3,908 (3,893–3,970) | +875 % |
| Zápisy za sekundu, 16 klientov | 3466 (3422–3845) | 3369 (3344–3412) | −3 % |
| SST približne 1 GB dát, s | 14,75 (14,68–14,92) | 15,36 (15,10–15,59) | +4 % |

Rozdiel pri zápisoch je menší než rozptyl medzi behmi bez TLS, preto ho netreba preceňovať. Aplikácie by mali spojenia udržiavať (connection pool), aby cenu TLS handshake neplatili pri každom dopyte.

Podmienky merania: všetky tri uzly bežali na jednom počítači v Docker Desktop (8 CPU). Čísla preto vypovedajú o relatívnom rozdiele, nie o produkčnom výkone. Sieťová latencia medzi uzlami sa nemerala. Skript: `experiments/benchmark.sh`.

## Porovnanie s heslami

Tento prístup nie je lepší vo všetkom. Odstraňuje zdieľané a uhádnuteľné tajomstvá, ale pridáva správu certifikátov.

| Hľadisko | Heslá | Certifikáty a Unix socket |
| --- | --- | --- |
| Tajomstvo na disku | heslo v čitateľnej podobe v konfigurácii alebo v premennej prostredia | súkromný kľúč je stále súbor, práva k súborom sú rovnako dôležité |
| Prenos po sieti | závisí od autentifikačného pluginu, ochranu zabezpečí TLS | súkromný kľúč sa neposiela |
| Hádanie a opakované použitie | slabé alebo zdieľané heslo sa dá uhádnuť či zneužiť inde | uhádnuť kľúč je prakticky nemožné |
| Platnosť | neobmedzená, ak ju neurčí politika | obmedzená, expirácia však môže spôsobiť výpadok |
| Odobratie prístupu | zmena hesla alebo zrušenie účtu | SQL účet sa dá zrušiť, pre uzly treba zmeniť CA alebo použiť zoznamy odvolaných certifikátov |
| Prevádzková náročnosť | nízka | PKI, sledovanie expirácie a rotácia |

Medzi uzlami heslá nie sú rovnocennou alternatívou. Replikácia Galery nemá prihlásenie heslom, uzly sa overujú len certifikátmi. Heslo sa tradične používalo pre SST, zapísané v `wsrep_sst_auth`.

Ukradnutý súkromný kľúč poslúži útočníkovi rovnako ako ukradnuté heslo, kým certifikát neexpiruje alebo sa nezablokuje. Najjasnejší prínos má Unix socket pre lokálneho správcu a zálohovanie, kde neexistuje žiadne tajomstvo na ukradnutie.

Expiráciu a Unix socket overili testy tejto práce. Tvrdenia o hádaní hesiel, prenose po sieti a zoznamoch odvolaných certifikátov vychádzajú zo všeobecných znalostí a netestovali sa.

## Prevádzkové kompromisy a záver

Bezheslové mTLS odstraňuje obe slabiny z úvodu pri malej réžii. Cenou je, že dostupnosť klastra začne závisieť od správy certifikátov.

| Prínos | Cena alebo riziko | Opatrenie |
| --- | --- | --- |
| Žiadne heslá v konfigurácii | súkromné kľúče sú stále súbory na disku | prísne práva, oddelený zväzok pre každý uzol |
| Šifrovaný prenos medzi uzlami | expirácia zabráni uzlom znovu sa pripojiť | sledovať dátum expirácie a rotovať vopred |
| Uzol sa overuje certifikátom | hocikto s certifikátom od `cluster-ca` sa môže pripojiť | samostatná CA len pre uzly, chrániť jej kľúč |
| Lokálna správa bez hesla | OS `root` znamená plný prístup k databáze | obmedziť prístup do kontajnera a na hostiteľa |
| Malý vplyv na zápis a SST | nové spojenie je približne o 3,5 ms drahšie | connection pooling |

Expiráciu certifikátov uzlov healthcheck nezachytil, preto ju treba sledovať samostatne. Príklad kontroly, ktorá zlyhá 30 dní vopred:

```bash
openssl x509 -checkend 2592000 -noout -in /certs/cluster.pem
```

Obmedzenia tejto práce:

- Súkromné kľúče CA sú v Docker zväzku na tom istom počítači. V produkcii patria do samostatnej PKI alebo trezoru tajomstiev.
- Odvolávanie certifikátov (CRL, OCSP) sa netestovalo. Nástroj `socat`, ktorý prenáša SST, CRL nekontroluje.
- Rotácia sa vykonáva skriptom, nie automaticky.
- Merania pochádzajú z jedného počítača.

## Zdroje

- MariaDB Documentation: [Securing Communications in Galera Cluster](https://mariadb.com/docs/galera-cluster/galera-security/securing-communications-in-galera-cluster)
- MariaDB Documentation: [Encryption vs Authentication in Galera Cluster](https://mariadb.com/docs/galera-cluster/galera-security/encryption-vs-authentication-in-galera-cluster)
- Medium (@x0goe): [How to set up MariaDB Galera Cluster for high availability](https://medium.com/@x0goe/how-to-set-up-mariadb-galera-cluster-for-high-availability-3e4ffcda7035)

Druhý zdroj upozorňuje, že režim `wsrep_ssl_mode=SERVER` šifruje bez overenia druhej strany. MariaDB 12.3.4 použitá v tejto práci túto premennú nemá a pripojenie na port 4567 bez certifikátu odmietla.
