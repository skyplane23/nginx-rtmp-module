# Test local pentru variante HLS dinamice

Pentru protecția la tăieri repetate, filtrarea segmentelor invalide și
comparația dintre `plain` și `aligned`, vezi [configurarea și rezultatele](guard.md).

Pentru testele separate de timestampuri RTMP și de sincronizare LOW/HIGH,
vezi [diagnosticul și comenzile de reproducere](timing.md).

Pentru cazul în care video H.264 se decodează prin RTMP, dar segmentele
TS folosesc parametri AVC vechi, vezi [testul SPS/PPS](sps-pps.md).

Copiază [arhiva oficială Nginx 1.23.0](https://nginx.org/download/nginx-1.23.0.tar.gz)
în rădăcina fork-ului și rulează comenzile de mai jos cu Docker în mod Linux.
Build-ul verifică amprenta SHA-256 a arhivei înainte de extragere.

```sh
docker build -f lab/Dockerfile -t nginx-rtmp-lab:dynamic .
docker run --rm --network none nginx-rtmp-lab:dynamic
```

## Configurare în fork

În blocul RTMP `application` care conține directivele `hls_variant` se pot adăuga

```nginx
hls_variant_dynamic on;
hls_variant_timeout 15s;
```

Filtrarea este dezactivată implicit. Pragul implicit este de 15 secunde și
acceptă valori pozitive în secunde întregi. Alege un prag mai mare decât
intervalul maxim obișnuit dintre două segmente, ținând cont de cadrele cheie.

La publicarea unui playlist media, modulul rescrie masterul. Pentru celelalte
variante verifică data modificării playlistului și existența ultimului fișier
TS cu dimensiune nenulă. Citește maximum 1024 de octeți de la finalul
playlistului local, folosind formatul MPEG-TS scris de modul. Păstrează
ordinea din configurație. Nu face cereri HTTP la fiecare spectator.

## Ce verifică testul

- Două procese worker, FFmpeg cu intrări sintetice 1280×720 și 960×540.
- Fără filtrare, masterul anunță 540p chiar dacă URL-ul răspunde cu 404.
- Cu filtrare, FFmpeg decodează video prin masterul care conține doar 720p.
- Un playlist recent cu segment absent este exclus.
- Două canale simultane pot avea liste diferite de rezoluții.
- 540p se blochează și revine, 720p se oprește și repornește.
- Funcționează atât cu `hls_nested on`, cât și cu `off`.
- După oprirea ambelor surse, curățarea standard HLS elimină masterul.

În laborator fragmentele au 1 s, pragul este 3 s, iar fereastra HLS este 8 s.
Aceste valori accelerează testul. Codul de ieșire 0 indică succes.

## Limite

O variantă oprită poate rămâne listată până la prima rescriere după expirarea
pragului. Dacă se opresc toate sursele, nu mai există rescrieri. Cu
`hls_cleanup on`, Nginx șterge ulterior masterul și răspunde cu HTTP 404.
Pentru fereastra de 60 s de pe server, scanarea are loc la fiecare 120 s și
poate dura aproximativ 1–3 minute până dispare masterul. Cu `hls_cleanup off`
poate rămâne pe disc până la următoarea publicare.

Testul acoperă selecția la deschiderea canalului. Un player care păstrează
în memorie masterul inițial poate necesita redeschidere după o întrerupere.
Înainte de activare pe server, verifică și aplicația IPTV afectată cu durata
reală a fragmentelor și cu autentificarea de pe serverul de test.
