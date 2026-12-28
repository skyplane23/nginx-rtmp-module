# Diagnostic RTMP și HLS · 24 decembrie 2026

Testele reproduc două mecanisme independente cu protecțiile opționale oprite.
Înainte de modificările HLS, cele 52 de fișiere C, antete și fișierul config, numărate
împreună, au coincis după normalizarea CRLF cu sursele buildului al cărui
executabil avea aceeași amprentă SHA-256 ca procesul Nginx activ.

## Reproducere

Din rădăcina repository-ului, cu arhiva Nginx indicată în [README](README.md)
și Docker în mod Linux, rulează în PowerShell

```powershell
docker build -f lab/Dockerfile -t nginx-rtmp-lab:guard .
docker run --rm --network none --cpus=3 --memory=768m --mount "type=bind,source=$($PWD.Path)\lab,target=/cases,readonly" --entrypoint /bin/bash nginx-rtmp-lab:guard /cases/timing.sh
```

Testele se execută numai în containerul efemer, pe loopback. Fișierele lab
sunt montate în citire. Nu folosi direct pe un server. Codul 0 indică
reproducerea comportamentului actual, inclusiv anomaliile așteptate.
[Testele cu protecția activată](guard.md) verifică separat corecțiile.

## 1. Două ceasuri media

[Publisherul de test](timing-publisher.pl) trimite video sintetic H.264 și
marcaje de timp în mesaje AAC fără mostre audio. Este un test de timestampuri,
nu un test de decodare audio. Trimite antete RTMP tip 0 cu continuări tip 3.
Nu simulează toate formele de compresie a antetelor sau reconectările.

| Pornire în ms | Avansul ceasului secundar | Rezultat în 12 secunde de conținut |
|---|---:|---|
| 0 | 0 | 3 segmente, 0 tăieri forțate |
| 16.772.000 | 0 | 3 segmente, 0 tăieri forțate |
| 33.549.000 | 0 | 3 segmente, 0 tăieri forțate |
| 0 | 33.554.432 ms | 1.122 tăieri forțate, 561 fișiere de 376 octeți |

În ultimul caz, playlistul LOW a inclus durate de 0,000 s și discontinuități
succesive. Masterul a anunțat atât LOW cât și HIGH. Testul verifică și
prezența unui segment de 5 s pe HIGH. Pragurile traversate sincron au fost
un control. Decalajul din ultimul test a fost impus explicit.

### Explicația în cod

- [Parserul RTMP](../ngx_rtmp_handler.c#L355) citește câmpul de 24 biți
  și extensia, apoi aplică delta. Vezi și [specificația RTMP §5.3.1](https://rtmp.veriskope.com/pdf/rtmp_specification_1.0.pdf#page=16).
- [Audio](../hls/ngx_rtmp_hls_module.c#L1842) și
  [video](../hls/ngx_rtmp_hls_module.c#L2125) dau timestampul RTMP înmulțit
  cu 90 aceleiași [funcții de fragmentare](../hls/ngx_rtmp_hls_module.c#L1673).
  La un salt înapoi peste 1 s sau înainte peste durata maximă (implicit 50 s
  cu fragmente de 5 s), se forțează închiderea și redeschiderea fragmentului,
  inclusiv pe un mesaj audio sau în absența unui cadru-cheie. Dacă pistele
  alternează între valori incompatibile, fiecare schimbare de pistă poate
  declanșa o altă tăiere. Corecția ulterioară a ceasului AAC nu o poate preveni.
- [Filtrul de variante](../hls/ngx_rtmp_hls_module.c#L408) verifică pentru
  propria variantă dacă există fragmente. Pentru cealaltă verifică vechimea
  playlistului și existența unui ultim fișier nenul. Ambele criterii pot fi
  satisfăcute de o variantă grav deteriorată.

### Legătura cu incidentul

Între 16:32 și 16:50 inclusiv UTC pe 20 decembrie, o conexiune a produs
106.982 tăieri forțate, adică 93,84 pe secundă. Valorile absolute au fost
între 33.554.415 și 33.554.454 ms. Adunând câte două salturi consecutive
cu semne opuse se elimină decalajul dintre piste și rămâne timpul dintre
două reveniri la aceeași pistă. Pentru ceasul din față, 35.660 de perechi
au dat 21 ms și 17.831 au dat 22 ms. Pentru cel din urmă au rezultat
16, 17, 33 sau 34 ms. Aceste ritmuri corespund unui ceas AAC cu
1.024 mostre la 48 kHz și unuia video de aproximativ 60 fps. Mesajele
de eroare nu identifică direct pista sau canalul.

În 20 decembrie, 538.594 din 539.344 de tăieri forțate pe server au avut
modulul saltului la cel mult 50 ms de 2 × 2²⁴ ms. În 22 decembrie raportul
a fost 1.013.289 din 1.014.430. Sunt evenimente de server, fără atribuire
automată aceluiași canal sau client. O pierdere a biților superiori pe
o pistă este plauzibilă. Nu am stabilit unde apare aceasta.

## 2. LOW și HIGH cu intervale diferite între cadrele-cheie

[Testul](timing.sh) publică separat, accelerat, două perechi de videoclipuri
de 306 secunde la 60.000/1.001 fps cu aceeași origine temporală. Playlistul
este de 60 s, iar durata minimă configurată a segmentului este de 5 s.

| GOP LOW / HIGH (cadre) | Durate tipice LOW / HIGH | TARGETDURATION | MEDIA-SEQUENCE final |
|---|---|---|---|
| 120 / 120 | 6,006 / 6,006 s | 6 / 6 | 39 / 39 |
| 105 / 120 | 5,255 / 6,006 s | 5 / 6 | 47 / 39 |

Pentru fluxul video obișnuit, după pragul de 5 s, primul cadru-cheie
eligibil determină tăierea. Fiecare variantă își calculează separat
[durata țintă](../hls/ngx_rtmp_hls_module.c#L611). Experimentul arată cum
pot apărea diferențele observate. Nu cunoaștem GOP-urile istorice NFL.

[RFC 8216 §6.2.4](https://www.rfc-editor.org/rfc/rfc8216#section-6.2.4)
cere durate țintă egale și marcaje de timp concordante pentru același
conținut. [§6.3.2](https://www.rfc-editor.org/rfc/rfc8216#section-6.3.2)
permite numerotări independente. Egalizarea artificială a numerelor
fișierelor nu ar demonstra sincronizarea. Nu am emulat playerul Samsung
și nu am reprodus direct blocarea acestuia.

## Următoarea verificare în exploatare

1. La primul salt mare, corelează local ID-ul conexiunii cu un identificator
   de canal fără chei. Păstrează un eșantion limitat de tipuri audio/video,
   identificatori de chunk stream, format de antet, valori pe 24 biți,
   timestamp extins, delta aplicată și timestamp rezultat, înainte de HLS.
   Compară cu ieșirea publisherului. Nu jurnaliza payload, tokenuri sau URL-uri.
2. Urmărește LOW și HIGH la același eveniment, cu PTS/DTS pentru cadre
   corespondente, intervale între cadre-cheie, discontinuități și durate.
   Testează întâi surse cu cadre-cheie aliniate. O simplă modificare
   a duratei declarate în playlist nu realiniază conținutul.
3. Repetă cu o sursă reală de test [verificările de izolare și recuperare](guard.md).
   Filtrarea masterului singură nu oprește avalanșa de fișiere.
