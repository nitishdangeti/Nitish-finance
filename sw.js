// Finance Calculator: an offline copy of the app for home-screen use.
// Network first: whenever the network answers you get that answer (and the copy is updated); the saved copy is only
// used when the network fails. Supabase (your data, logins) and anything that isn't a GET never go through here.
const CACHE = "nitish-finance-v1";
// the exact library files index.html loads: keep in step with its <script src> and loadPdfJs()
const CDN = [
  "https://cdn.jsdelivr.net/npm/@supabase/supabase-js@2.119.2",
  "https://cdnjs.cloudflare.com/ajax/libs/pdf.js/3.11.174/pdf.min.js",
  "https://cdnjs.cloudflare.com/ajax/libs/pdf.js/3.11.174/pdf.worker.min.js",
];
const APP = ["./", "manifest.webmanifest", "icons/icon-180.png", "icons/icon-192.png", "icons/icon-512.png", "icons/icon-maskable-512.png"];

// a library file as a readable (CORS) copy: it works for the page's <script> tag and can be checked before saving
function saveCdn(url){
  return fetch(url, { mode: "cors", credentials: "omit" })
    .then(r => r.status === 200 ? caches.open(CACHE).then(c => c.put(url, r)) : null).catch(() => {});
}

self.addEventListener("install", event => {
  self.skipWaiting();
  // a first copy, so the app opens offline even after a single visit; a file that can't be fetched is just skipped
  event.waitUntil(caches.open(CACHE).then(cache => Promise.all(
    APP.map(u => cache.add(new Request(u, { cache: "reload" })).catch(() => {})).concat(CDN.map(saveCdn)))).catch(() => {}));
});

self.addEventListener("activate", event => {
  // only this app's older copies: other apps on the same site keep theirs
  event.waitUntil(caches.keys()
    .then(keys => Promise.all(keys.filter(k => k.startsWith("nitish-finance-") && k !== CACHE).map(k => caches.delete(k))))
    .then(() => self.clients.claim()));
});

function fromCache(req, own){
  const opts = { ignoreVary: true, ignoreSearch: own && req.mode === "navigate" };
  return caches.open(CACHE)
    .then(c => c.match(req, opts).then(hit => hit || (req.mode === "navigate" ? c.match(self.registration.scope, { ignoreVary: true }) : null)))
    .then(hit => hit || Response.error());
}

self.addEventListener("fetch", event => {
  const req = event.request;
  if(req.method !== "GET") return;                                         // saving, deleting, logging in: untouched
  const url = new URL(req.url);
  if(/(^|\.)supabase\.co$/i.test(url.hostname)) return;                    // your data is never stored here
  const own = url.origin === self.location.origin, cdn = CDN.includes(url.href);
  if(!own && !cdn) return;
  event.respondWith(fetch(req).then(res => {
    if(res.status === 200 && (own ? res.type === "basic" : res.type === "cors")){
      const copy = res.clone();
      caches.open(CACHE).then(c => c.put(own ? req : url.href, copy)).catch(() => {});
    } else if(cdn && res.type === "opaque"){
      // a <script> tag's answer can't be checked: keep (or fetch once) a readable copy instead
      caches.open(CACHE).then(c => c.match(url.href, { ignoreVary: true })).then(hit => hit || saveCdn(url.href)).catch(() => {});
    }
    return res;
  }, () => fromCache(req, own)));
});
