# Protecția HLS la salturi de timestamp

Modificarea nu schimbă sursa RTMP, autentificarea, limita de dispozitive sau
configurația encoderului. Testele de laborator nu folosesc un client real.
Cele trei opțiuni noi sunt implicit oprite. Corecția duratei se aplică
și cu ele oprite. Un pachet întârziat din fragmentul precedent nu mai
transformă o diferență negativă într-o durată enormă. La un cadru-cheie
eligibil, diferența dintre timestampurile video determină dacă se taie
fragmentul și ce durată se declară, chiar dacă audio a ajuns mai departe.

## Configurația testată

În aplicația RTMP cu variante configurate, laboratorul folosește

```nginx
hls_variant_dynamic on;
hls_variant_timeout 15s;
hls_diagnostics on;
hls_fragment_guard on;
hls_variant_health on;
```

- **Diagnostic.** Înlocuiește eroarea pentru fiecare tăiere cu cel mult
  un avertisment pe tip de eveniment la 5 secunde per publicare. La închidere
  apare un rezumat dacă s-au detectat anomalii. PID-ul și ID-ul conexiunii
  permit corelarea. Valorile sunt cele primite de HLS după parsarea RTMP.
  `skew_ms` reprezintă audio minus video când `paired=1`. `forced` numără
  solicitările de tăiere forțată, `empty` fragmentele cu durată zero sau
  pe care protecția le elimină pentru lipsa conținutului media necesar,
  `skipped` mesajele omise, `sequence` poziția următorului fragment, diferită
  de primul număr din fereastra publicată. Evenimentele noi nu includ URL,
  numele fluxului sau IP-ul. Sunt de nivel `warn`.
- **Protecție.** În timpul scrierii, testul de salt existent se declanșează
  peste `hls_max_fragment` sau la mai mult de o secundă înapoi față de
  începutul fragmentului. Un salt izolat pe o limită validă, cu ceasuri
  compatibile, poate continua direct. În celelalte cazuri modulul închide
  fragmentul curent, golește tamponul AAC și suspendă scrierea. Consideră
  repetate cererile de tăiere la mai puțin de o secundă de timp real.
  La pornire verifică și diferența dintre piste înainte de primul fragment.
  Elimină fragmentele cu durata zero sau fără pachete media scrise.
  Dacă primul cadru video provoacă suspendarea, elimină și fragmentul
  care conține doar audio de pe ceasul incompatibil. În aceste cazuri
  secvența rămâne pe loc. O publicare exclusiv audio își poate scrie
  ultimele date AAC la deconectare, inclusiv fără mesajul RTMP de final.
- **Reluare.** Se cer trei mesaje consecutive cu progres pe pista lor de cel
  mult o secundă și diferență între piste de cel mult o secundă, apoi un
  cadru-cheie pentru video sau o limită audio la fluxul exclusiv audio.
  Se marchează discontinuitatea. Pragurile sunt alegeri experimentale.
  Un salt legitim pe ambele piste poate pierde conținut până la următorul
  cadru-cheie. În testul de la secunda 3 reluarea a avut loc la secunda 4.
  Dacă o pistă deja observată dispare, ceasul ei rămas în urmă poate împiedica
  reluarea până la resincronizare sau republicare.
- **Selecția variantelor.** Necesită `hls_variant_dynamic on`. La fiecare
  rescriere, fiecare worker verifică pe disc și propriul playlist. Ultima
  intrare trebuie să aibă durată pozitivă și fișier TS mai mare de 376 B.
  Acesta este un filtru minimal pentru ieșirea MPEG-TS locală. Nu validează
  decodarea. Comentariul final `# suspended` exclude o fereastră suspendată
  păstrată pentru `hls_continuous`. Dacă niciuna nu se califică, la
  reevaluare se elimină masterul, deci URL-ul poate răspunde 404. Actualizarea
  masterului ajută clienții care îl citesc din nou. Scrierile simultane se
  pot suprapune până la următoarea actualizare.

## Reproducere în PowerShell

Din rădăcina proiectului, cu Docker Linux și arhiva din [README](README.md),
rulează fiecare test în propriul container efemer.

```powershell
docker build -f lab/Dockerfile -t nginx-rtmp-lab:guard .
if ($LASTEXITCODE) { throw "Build eșuat" }
foreach ($script in 'test.sh', 'timing.sh', 'guard.sh', 'slicing.sh') {
    docker run --rm --network none --cpus=3 --memory=768m --mount "type=bind,source=$($PWD.Path)\lab,target=/cases,readonly" --entrypoint /bin/bash nginx-rtmp-lab:guard "/cases/$script"
    if ($LASTEXITCODE) { throw "Test eșuat $script" }
}
```

## Rezultatele din 24 decembrie 2026

[Controlul](timing.sh) reproduce avalanșa cu protecția oprită.
[Testul protecției](guard.sh) folosește FFmpeg și [un publisher RTMP local](timing-publisher.pl).
Pista AAC folosește doar marcaje temporale fără mostre audio.
Duratele mari sunt de conținut trimis accelerat.

| Scenariu | Observație |
|---|---|
| Pachet la 4.990 s după limita de 5 s | Buildul anterior a scris `TARGETDURATION=204963823041217`. Corecția păstrează 5. Protecția elimină coada nulă. |
| Decalaj inițial de 33 554 432 ms, 12 s | Fără protecție, 1 122 tăieri și 561 fișiere de 376 B. Cu protecție, zero fragmente pe pista defectă și HIGH disponibil. |
| 19 minute, decalaj introdus după 6,5 s | 1 solicitare de tăiere, 121 141 mesaje omise, 2 fragmente totale, zero fragmente goale. |
| Decalaj în ambele sensuri între 2 și 4,5 s | Reluare la 5 s, verificare cadru-cheie și decodare video în același flux. |
| RTMP cu antete 0, 1, 2, 3 și delta extinsă la 1 și 2 | Traversarea normală a limitei de 24 biți nu produce avalanșa. Saltul injectat produce o singură discontinuitate suplimentară. |
| Două procese worker, 12 publicări concurente | Cele 6 mastere conțin ambele variante după recuperare. |

### Audio înaintea primului cadru video · 28 decembrie 2026

[Testul de regresie](guard.sh) trimite 5 sau 24 de marcaje AAC înainte
de antetul AVC, cu ceasul audio avansat cu 50 331 648 ms. Durata crește
în timp ce datele audio pot fi încă în tampon.

| Pornire | Build 5416e5f | Cu protecția corectată |
|---|---|---|
| 5 marcaje | 0,085 s, 376 B, doar PAT și PMT | Niciun TS publicat |
| 24 de marcaje | 0,490 s, 752 B, audio fără video | Niciun TS publicat |

Pe o fereastră nouă, LOW lipsește din master cât timp este suspendat.
După resincronizare, primul segment video se poate decoda și are ID 0.
La o pornire defectă cu `hls_continuous on`, testul verifică păstrarea
ferestrei anterioare, marcarea ei ca suspendată și reluarea fără salt
de secvență. Separat, o publicare exclusiv audio cu aceeași durată
de 0,085 s produce un TS cu pachete media. Testul verifică scrierea
acestor pachete, fără să valideze decodarea audio.

### Audio în avans la tăierea video

Cu audio în avans cu 200 ms, buildul `e2f3fca` declara 5,192 și 5,184 s
pentru două fragmente cu începuturi video distanțate la 5,000 s.
Testul compară `EXTINF` cu timpul primului pachet video din fiecare TS
și verifică atât configurația implicită, cât și protecția activată.
Pentru cadre-cheie la 4,9 s și la 9,8 s și o țintă de 5 s, primul
fragment trebuie să se încheie la 9,8 s. Avansul audio nu trebuie să
provoace o tăiere prematură la 4,9 s.

### Alinierea LOW și HIGH

[Experimentul separat](slicing.sh) compară 306 s la 60000/1001 fps,
fragmente de 5 s, 12 intrări în fereastră și `hls_continuous on`.
La repornire, LOW trimite două publicări de 153 s cu ceasul resetat.

| GOP LOW/HIGH | Secvențe plain | Secvențe aligned |
|---|---|---|
| 120/120 | 39/39 | 48/48 |
| 105/120 | 47/39 | 48/48 |
| 120/120 cu LOW repornit | 40/39 | 48/48 |

Cu GOP diferit, chiar și la 48/48, LOW declară o durată țintă de 5 s
și HIGH de 6 s. Numerotarea egală nu demonstrează că aceleași cadre se
află la limitele segmentelor. Nu am activat `aligned` în afara experimentului.

## Decizie de lansare

Recomand mai întâi diagnosticul pe un singur canal, apoi testarea protecției
și a filtrării cu o sursă reală de test. Verificați ceasurile, durata până
la primul cadru, reluarea, numărul de segmente și răspunsurile HTTP.
Dezactivarea celor trei opțiuni oprește funcțiile opționale. Pentru a reveni
și la calculul vechi al duratelor este necesar binarul anterior.

Pentru cazul SET IPTV trebuie verificată separat trecerea LOW → HIGH cu
cadre-cheie sincronizate la encoder și cu playerul afectat. Originea saltului
de timestamp și cauza celor 885 de playlisturi HIGH fără cereri de segmente
rămân neconfirmate.
