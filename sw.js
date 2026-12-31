/* Headspace day planner — offline cache.
   BUMP THIS VERSION whenever you upload a new index.html,
   otherwise phones keep serving the old copy from cache. */
const CACHE = 'headspace-v61';
const FILES = ['./','./index.html','./manifest.webmanifest',
               './icon-180.png?v=3','./icon-192.png?v=3','./icon-512.png?v=3','./icon-512-maskable.png?v=3'];

self.addEventListener('install', e => {
  e.waitUntil(caches.open(CACHE).then(c => c.addAll(FILES)).then(() => self.skipWaiting()));
});

self.addEventListener('activate', e => {
  e.waitUntil(
    caches.keys()
      .then(keys => Promise.all(keys.filter(k => k !== CACHE).map(k => caches.delete(k))))
      .then(() => self.clients.claim())
  );
});

/* Network first so an update is picked up as soon as you are online,
   falling back to the cache so the app still opens on a plane. */
self.addEventListener('fetch', e => {
  if (e.request.method !== 'GET') return;
  /* cloud sync talks to Supabase. Never cache that, and never answer it from the
     cache, or an offline read would come back as the index page instead of data. */
  if (/\.supabase\.co$/.test(new URL(e.request.url).hostname)) return;
  /* the page that connects Claude is sent there with a request in its address: never kept */
  if (/\/connect\.html$/.test(new URL(e.request.url).pathname)) return;
  e.respondWith(
    fetch(e.request)
      .then(res => {
        const copy = res.clone();
        caches.open(CACHE).then(c => c.put(e.request, copy)).catch(() => {});
        return res;
      })
      .catch(() => caches.match(e.request).then(r => r || caches.match('./index.html')))
  );
});

/* a reminder from the server (supabase/functions/remind). The tag matches the one the open
   app uses for the same task, so the two can never both stay on screen. */
self.addEventListener('push', e => {
  let m = {};
  try { m = e.data.json(); } catch (err) {}
  e.waitUntil(self.registration.showNotification(m.title || 'Headspace', {
    body: m.body || '', tag: 'hs-' + (m.id || ''), icon: './icon-192.png?v=3', data: { id: m.id }
  }));
});
self.addEventListener('notificationclick', e => {
  e.notification.close();
  const id = (e.notification.data || {}).id || '';
  e.waitUntil(self.clients.matchAll({ type: 'window', includeUncontrolled: true }).then(l => {
    if (!l.length) return self.clients.openWindow('./#t=' + encodeURIComponent(id));
    return l[0].focus().then(c => (c || l[0]).postMessage({ open: id }));
  }));
});
