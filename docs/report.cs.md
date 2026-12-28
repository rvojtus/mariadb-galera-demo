[Slovenčina](report.sk.md) · **Čeština** · [English](report.en.md)

# Bezheslová mTLS replikace v MariaDB Galera Cluster

Rastislav Vojtuš · 27. 12. 2026

## Úvod

Hesla v konfiguračních souborech a nešifrovaný přenos mezi uzly lze v MariaDB Galera Cluster odstranit bez úprav aplikace či databáze. Práce to ukazuje na tříuzlovém clusteru MariaDB 12.3.4 v Docker Compose.

Řešení spojuje dva mechanismy:

- lokální autentizaci přes Unix socket, kde identitu procesu potvrzuje jádro operačního systému (`SO_PEERCRED`),
- oboustrannou autentizaci certifikáty X.509 (mTLS) pro replikaci i přenos celých databázových snímků (SST).

Součástí je zhodnocení provozní ceny: správa životního cyklu certifikátů, výkonnostní režie a riziko výpadku při expiraci.

## Architektura řešení

Cluster tvoří tři uzly a dvě oddělené certifikační autority: `db-ca` pro SQL připojení a `cluster-ca` pro komunikaci mezi uzly.

| Spojení | Port | Ověření identity | Důvěryhodná CA |
| --- | --- | --- | --- |
| Aplikace → uzel | TCP 3306 | klientský certifikát | `db-ca` |
| Replikace (write-set) | TCP 4567 | mTLS | `cluster-ca` |
| Inkrementální přenos (IST) | TCP 4568 | mTLS | `cluster-ca` |
| Úplný přenos (SST) | TCP 4444 | mTLS | `cluster-ca` |
| Nástroj SST → lokální server | Unix socket | identita uživatele OS | jádro OS |
| Správa (`root`), healthcheck | Unix socket | identita uživatele OS | jádro OS |

Dvě autority jsou nutné, protože Galera nemá seznam povolených uzlů. Přijme každého, jehož certifikát vede k důvěryhodné CA. Test potvrdil, že klientský certifikát podepsaný `db-ca` je na portu 4567 odmítnut chybou `unknown ca`.

## Lokální autentizace přes Unix socket

Při připojení přes Unix socket server nevyžaduje heslo, ale zjistí od jádra, který uživatel operačního systému je na druhé straně (`SO_PEERCRED`). Tuto informaci klient nemůže zfalšovat. V MariaDB to zajišťuje plugin `unix_socket`.

```sql
ALTER USER root@localhost IDENTIFIED VIA unix_socket;
CREATE USER mysql@localhost IDENTIFIED VIA unix_socket;
GRANT RELOAD, PROCESS, LOCK TABLES, BINLOG MONITOR, REPLICA MONITOR ON *.* TO mysql@localhost;
```

| Uživatel OS v kontejneru | Přihlášení jako | Výsledek |
| --- | --- | --- |
| `root` | `root` | povoleno |
| `mysql` | `root` | ERROR 1698, odmítnuto |
| `mysql` | `mysql` | povoleno, jen práva pro zálohování |
| `nobody` | `mysql` | ERROR 1698, odmítnuto |

Účet `mysql@localhost` používá nástroj `mariabackup` během SST, takže pro něj neexistuje heslo, které by šlo uložit nebo ukrást. Důsledek: kdo v kontejneru získá účet OS `root`, má plný přístup k databázi.

## mTLS pro replikaci, IST a SST

Replikace a IST se šifrují volbami Galery, SST má vlastní konfiguraci v sekci `[sst]`.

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

Při testování se ukázala dvě úskalí (ověřeno na 11.8.10 i 12.3.4):

- Volby `ssl-ca`, `ssl-cert`, `ssl-key` ze sekce `[mariadbd]` přebijí stejnojmenné volby v `[sst]`. SST pak použije certifikát SQL serveru a selže. Pomáhají starší názvy `tca`, `tcert`, `tkey`.
- Pokud `wsrep_sst_auth` zůstane prázdné, server pro SST vytvoří dočasného uživatele s heslem. Hodnota `"mysql:"` místo toho použije účet vázaný na Unix socket.

## Důkaz šifrování na síti

Bez TLS je vložený testovací řetězec čitelný v replikaci, IST i SST. S TLS se v zachyceném provozu nenachází ani jednou.

| Kanál | Bez TLS: počet nálezů | S TLS: počet nálezů |
| --- | --- | --- |
| Replikace (4567) | 2 | 0 |
| SST (4444) | 1 | 0 |
| IST (4568) | 2 | 0 |

Postup: do tabulky se vloží řetězec `TOPSECRET-4111-1111`, uzel `galera3` se smaže a připojí znovu, potom se vloží druhý řádek. Síťový provoz uzlu se zachytí do souboru pcap (lze jej otevřít ve Wiresharku) a prohledá se po jednotlivých TCP tocích. Skript: `experiments/encryption.sh`.

## Životní cyklus certifikátů

Expirace cluster nezastaví okamžitě. Projeví se až při nejbližším novém spojení, tedy často při restartu nebo výpadku, kdy je cluster nejzranitelnější.

### Expirace certifikátů uzlů (`cluster-ca`)

| Situace po expiraci | Pozorované chování |
| --- | --- |
| Běžící cluster | 3 uzly zůstaly spojené, zápis i čtení fungovaly, healthcheck hlásil `healthy` |
| Restart jednoho uzlu | uzel se nepřipojil (`certificate has expired`), cluster pokračoval se 2 uzly |
| Zastavení a spuštění clusteru | nastartoval jen první uzel, další dva se nepřipojily |
| Po vydání nových certifikátů | cluster se vrátil na 3 uzly |

### Expirace certifikátů SQL (`db-ca`)

- Nová připojení selhala s chybou `certificate has expired`. Již otevřené spojení fungovalo dál.
- Selhal i lokální `root` přes Unix socket, protože klient i tam navazuje TLS a ověřuje certifikát. Pomůže přepínač `--skip-ssl`.
- Healthcheck označil všechny uzly jako `unhealthy`, přestože cluster měl stále 3 uzly.
- Po obnovení certifikátu serveru a příkazu `FLUSH SSL` byl ještě potřeba nový klientský certifikát.

### Rotace bez výpadku

Příkaz `FLUSH SSL` načte nové certifikáty pro SQL i pro Galeru bez restartu. Během celé rotace včetně výměny obou CA proběhlo 340 zápisů a žádný neselhal (klient při restartu přepnul na jiný uzel).

1. Uzly (a klienti) začnou důvěřovat staré i nové CA.
2. Nová CA vydá nové certifikáty a ty se načtou.
3. Stará CA se ze seznamu důvěryhodných odstraní.
4. Uzly se po jednom restartují.

> ⚠️ `FLUSH SSL` novou CA do Galery přidá, ale odstraněnou neodebere. Certifikát uzlu od staré CA byl na portu 4567 přijímán až do restartu uzlu. Při kompromitaci CA proto samotné `FLUSH SSL` nestačí.

Výměna `db-ca` má další komplikaci: `REQUIRE ISSUER` připouští jen jednu autoritu. Během přechodu je třeba omezení dočasně zúžit na `SUBJECT` a potom doplnit nového vydavatele.

Skripty: `experiments/expiry.sh`, `experiments/rotation.sh`.

## Výkonnostní režie

Výrazně se prodražilo jen navazování nového SQL spojení: z 0,40 ms na 3,91 ms. Propustnost zápisu a SST se změnily o jednotky procent.

| Měření (medián ze 3 běhů, rozsah v závorce) | Bez TLS | S TLS | Rozdíl |
| --- | --- | --- | --- |
| Nové spojení, ms | 0,401 (0,396–0,404) | 3,908 (3,893–3,970) | +875 % |
| Zápisy za sekundu, 16 klientů | 3466 (3422–3845) | 3369 (3344–3412) | −3 % |
| SST přibližně 1 GB dat, s | 14,75 (14,68–14,92) | 15,36 (15,10–15,59) | +4 % |

Rozdíl u zápisů je menší než rozptyl mezi běhy bez TLS, proto není třeba jej přeceňovat. Aplikace by měly spojení udržovat (connection pool), aby cenu TLS handshake neplatily u každého dotazu.

Podmínky měření: všechny tři uzly běžely na jednom počítači v Docker Desktop (8 CPU). Čísla proto vypovídají o relativním rozdílu, ne o produkčním výkonu. Síťová latence mezi uzly se neměřila. Skript: `experiments/benchmark.sh`.

## Porovnání s hesly

Tento přístup není lepší ve všem. Odstraňuje sdílená a uhodnutelná tajemství, ale přidává správu certifikátů.

| Hledisko | Hesla | Certifikáty a Unix socket |
| --- | --- | --- |
| Tajemství na disku | heslo v čitelné podobě v konfiguraci nebo v proměnné prostředí | soukromý klíč je stále soubor, práva k souborům jsou stejně důležitá |
| Přenos po síti | závisí na autentizačním pluginu, ochranu zajistí TLS | soukromý klíč se neposílá |
| Hádání a opakované použití | slabé nebo sdílené heslo lze uhodnout či zneužít jinde | uhodnout klíč je prakticky nemožné |
| Platnost | neomezená, pokud ji neurčí politika | omezená, expirace však může způsobit výpadek |
| Odebrání přístupu | změna hesla nebo zrušení účtu | SQL účet lze zrušit, pro uzly je třeba změnit CA nebo použít seznamy odvolaných certifikátů |
| Provozní náročnost | nízká | PKI, sledování expirace a rotace |

Mezi uzly hesla nejsou rovnocennou alternativou. Replikace Galery nemá přihlášení heslem, uzly se ověřují jen certifikáty. Heslo se tradičně používalo pro SST, zapsané ve `wsrep_sst_auth`.

Ukradený soukromý klíč poslouží útočníkovi stejně jako ukradené heslo, dokud certifikát neexpiruje nebo se nezablokuje. Nejjasnější přínos má Unix socket pro lokálního správce a zálohování, kde neexistuje žádné tajemství k ukradení.

Expiraci a Unix socket ověřily testy této práce. Tvrzení o hádání hesel, přenosu po síti a seznamech odvolaných certifikátů vycházejí z obecných znalostí a netestovala se.

## Provozní kompromisy a závěr

Bezheslové mTLS odstraňuje obě slabiny z úvodu při malé režii. Cenou je, že dostupnost clusteru začne záviset na správě certifikátů.

| Přínos | Cena nebo riziko | Opatření |
| --- | --- | --- |
| Žádná hesla v konfiguraci | soukromé klíče jsou stále soubory na disku | přísná práva, oddělený svazek pro každý uzel |
| Šifrovaný přenos mezi uzly | expirace zabrání uzlům znovu se připojit | sledovat datum expirace a rotovat předem |
| Uzel se ověřuje certifikátem | kdokoli s certifikátem od `cluster-ca` se může připojit | samostatná CA jen pro uzly, chránit její klíč |
| Lokální správa bez hesla | OS `root` znamená plný přístup k databázi | omezit přístup do kontejneru a na hostitele |
| Malý vliv na zápis a SST | nové spojení je přibližně o 3,5 ms dražší | connection pooling |

Expiraci certifikátů uzlů healthcheck nezachytil, proto je třeba ji sledovat samostatně. Příklad kontroly, která selže 30 dní předem:

```bash
openssl x509 -checkend 2592000 -noout -in /certs/cluster.pem
```

Omezení této práce:

- Soukromé klíče CA jsou v Docker svazku na tomtéž počítači. V produkci patří do samostatné PKI nebo trezoru tajemství.
- Odvolávání certifikátů (CRL, OCSP) se netestovalo. Nástroj `socat`, který přenáší SST, CRL nekontroluje.
- Rotace se provádí skriptem, ne automaticky.
- Měření pocházejí z jednoho počítače.

## Zdroje

- MariaDB Documentation: [Securing Communications in Galera Cluster](https://mariadb.com/docs/galera-cluster/galera-security/securing-communications-in-galera-cluster)
- MariaDB Documentation: [Encryption vs Authentication in Galera Cluster](https://mariadb.com/docs/galera-cluster/galera-security/encryption-vs-authentication-in-galera-cluster)
- Medium (@x0goe): [How to set up MariaDB Galera Cluster for high availability](https://medium.com/@x0goe/how-to-set-up-mariadb-galera-cluster-for-high-availability-3e4ffcda7035)

Druhý zdroj upozorňuje, že režim `wsrep_ssl_mode=SERVER` šifruje bez ověření druhé strany. MariaDB 12.3.4 použitá v této práci tuto proměnnou nemá a připojení na port 4567 bez certifikátu odmítla.
