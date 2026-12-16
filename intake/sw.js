/* HDB Intake service worker.
   Houdt de app-schil offline beschikbaar. Gegevens zelf staan in IndexedDB,
   niet hier: deze worker raakt de wachtrij nooit aan. */
var CACHE = 'hdb-intake-v1';
var SHELL = [
  './',
  './index.html',
  './manifest.webmanifest',
  './favicon.svg',
  './favicon-32.png',
  './apple-touch-icon.png',
  './fonts/poppins-latin-400-normal.woff2',
  './fonts/poppins-latin-500-normal.woff2',
  './fonts/poppins-latin-600-normal.woff2',
  './fonts/poppins-latin-ext-400-normal.woff2',
  './fonts/poppins-latin-ext-500-normal.woff2',
  './fonts/poppins-latin-ext-600-normal.woff2'
];

self.addEventListener('install', function (e) {
  e.waitUntil(caches.open(CACHE).then(function (c) { return c.addAll(SHELL); }).then(function () {
    return self.skipWaiting();
  }));
});

self.addEventListener('activate', function (e) {
  e.waitUntil(caches.keys().then(function (keys) {
    return Promise.all(keys.map(function (k) { return k === CACHE ? null : caches.delete(k); }));
  }).then(function () { return self.clients.claim(); }));
});

self.addEventListener('fetch', function (e) {
  var req = e.request;
  if (req.method !== 'GET') return;                       // uploads nooit cachen
  var url = new URL(req.url);
  if (url.origin !== self.location.origin) return;        // n8n en Cloudinary altijd live

  // Schil: eerst het netwerk, bij geen bereik de cache.
  e.respondWith(
    fetch(req).then(function (res) {
      if (res && res.ok) {
        var copy = res.clone();
        caches.open(CACHE).then(function (c) { c.put(req, copy); });
      }
      return res;
    }).catch(function () {
      return caches.match(req).then(function (hit) {
        return hit || caches.match('./index.html');
      });
    })
  );
});
