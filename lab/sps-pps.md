# Parametrii H.264 din fluxul RTMP

Când encoderul schimbă parametrii de decodare, îi poate trimite lângă
cadrele video, în timp ce antetul AVC al conexiunii rămâne vechi. În
configurația implicită, HLS elimină aceste actualizări și inserează
parametrii din antet înaintea fiecărui IDR. Un segment poate astfel să aibă
dimensiune și durată normale, dar să nu poată fi decodat independent.

## Activare și limite

Pentru a folosi parametrii actualizați, adaugă în aplicația RTMP care
generează HLS

```nginx
hls_inband_sps_pps on;
```

Valoarea implicită este `off`. Directiva se moștenește din `rtmp` și
`server`. Funcționează independent de `hls_fragment_guard`. Nu schimbă
ieșirea RTMP, DASH, înregistrările, autentificarea sau alegerea calității.

- Modulul pornește de la antetul AVC. Reține fiecare SPS și PPS după ID,
  inclusiv când vin în mesaje RTMP separate. Le inserează înaintea primului
  slice IDR și înaintea unui slice de tip 1 dacă au apărut schimbări.
  Starea se golește la republicare.
- Un antet AVC nou și complet înlocuiește seturile. Dacă lipsește un tip
  de set dintr-un antet valid, îl păstrează pe cel deja cunoscut.
  Retransmiterea identică a antetului anterior păstrează actualizările din
  flux. Dacă encoderul vrea să revină intenționat la acel antet, trebuie
  să retrimită seturile în flux sau să reînceapă publicarea.
- Sunt necesare un antet AVC inițial pentru lungimile NAL și cadre IDR
  semnalate corect. Dacă o actualizare este trunchiată, modulul continuă
  cu ultima dimensiune validă a câmpului de lungime. O schimbare reală a
  acesteia necesită un antet valid.
- Memoria suplimentară este de circa 18 KiB per conexiune de publicare.
  Limita este de 4096 de octeți pentru antetul AVC și, separat, pentru
  totalul fiecărui tip de set. Verificarea structurii și ID-urilor nu
  validează întregul flux H.264. La prima respingere dintr-o publicare
  apare avertismentul `hls: ignored malformed or too big H.264`.

## Reproducere locală în PowerShell

Folosește din rădăcina proiectului arhiva și Docker Linux din
[instrucțiunile de build](README.md).

```powershell
docker build -f lab/Dockerfile -t nginx-rtmp-lab:inband .
if ($LASTEXITCODE) { throw "Build eșuat" }
foreach ($mode in '--baseline', '--check') {
    docker run --rm --network none --cpus=3 --memory=768m --mount "type=bind,source=$($PWD.Path)\lab,target=/cases,readonly" --entrypoint /bin/bash nginx-rtmp-lab:inband /cases/sps-pps.sh $mode
    if ($LASTEXITCODE) { throw "Test eșuat $mode" }
}
```

[Testul](sps-pps.sh) generează video sintetic fără audio. [Generatorul
FLV](avc-fixture.pl) schimbă antetul și poziția seturilor fără să recodeze
cadrele. Ambele moduri reproduc întâi eroarea în aplicația de control.
`--baseline` testează intrări cu antet corect și funcționează și pe
binarul anterior. `--check` activează opțiunea în aplicația de test.

Fiecare caz trebuie să producă patru segmente, fiecare cu 30 de cadre
decodate separat și cu aceeași amprentă a pixelilor ca referința. Pentru
fluxul obișnuit se compară și fișierele TS octet cu octet. Sunt acoperite
lungimi NAL de 1, 2 și 4 octeți, delimitări între chunk-uri, actualizări
doar la primul IDR, mai multe ID-uri, schimbarea doar a PPS, antete
repetate, parțiale sau trunchiate și seturi invalide ori prea mari.

## Verificare izolată pe US West, 29 decembrie 2026

Două containere temporare au folosit binarul de test, fără porturi
publicate sau acces la scriere în directorul HLS de producție.

| Probă | Rezultat |
|---|---|
| Copii video cu antet AVC vechi introdus controlat, două segmente din fiecare dintre NBA3 HIGH, NBA3 LOW și NFL1 HIGH | Cu opțiunea oprită, 0/6 au reprodus referința. Cu opțiunea pornită, 6/6 au dat 60 de cadre identice cu referința. |
| Toate cele 18 fluxuri active pe RTMP, două verificări la momente diferite, fără schimbarea antetelor | 36/36 de segmente decodate câte 60 de cadre. Toate playlisturile au avansat. |
| Durata declarată față de diferența dintre primele DTS video ale segmentelor succesive | 54/54 de intervale cu abatere de cel mult 1 ms, cu corecția separată [EXTINF](guard.md). |

La verificarea inițială, și serviciul public decoda corect cele 36 de
segmente eșantionate. Defectul din ziua precedentă a fost reprodus
controlat. Cauza blocării în SET IPTV pe Samsung rămâne de verificat.
