// بيحفظ ملفات البرنامج عشان يفتح بسرعة حتى والنت ضعيف. البيانات نفسها دايماً من Supabase.
const V = 'orders-v2';
const SHELL = ['./', 'index.html', 'icon.svg', 'icon-192.png', 'manifest.webmanifest',
  'https://cdn.jsdelivr.net/npm/@supabase/supabase-js@2.119.2/dist/umd/supabase.js'];
self.addEventListener('install', e => { e.waitUntil(caches.open(V).then(c => c.addAll(SHELL)).then(() => self.skipWaiting())); });
self.addEventListener('activate', e => { e.waitUntil(caches.keys().then(k => Promise.all(k.filter(x => x !== V).map(x => caches.delete(x)))).then(() => self.clients.claim())); });
self.addEventListener('fetch', e => {
  const u = new URL(e.request.url);
  if (e.request.method !== 'GET' || u.hostname.endsWith('supabase.co') || u.hostname.endsWith('supabase.in')) return;
  e.respondWith(fetch(e.request, { cache: 'no-cache' }).then(r => { if (r.ok) { const c = r.clone(); caches.open(V).then(x => x.put(e.request, c)); } return r; })
    .catch(() => caches.match(e.request).then(r => r || caches.match('index.html'))));
});

// إشعار الأوردر الجديد: بيوصل حتى والشاشة مقفولة أو البرنامج مقفول
self.addEventListener('push', e => {
  let d = {};
  try { d = e.data ? e.data.json() : {}; } catch { d = { body: e.data ? e.data.text() : '' }; }
  e.waitUntil(self.registration.showNotification(d.title || 'أوردر جديد', {
    body: d.body || '', tag: d.tag || 'orders', renotify: true, icon: 'icon-192.png', badge: 'icon-192.png',
    requireInteraction: true, silent: false,
    vibrate: [800, 200, 800, 200, 800, 200, 1200], data: { url: self.registration.scope },
  }));
});
self.addEventListener('notificationclick', e => {
  e.notification.close();
  e.waitUntil(self.clients.matchAll({ type: 'window', includeUncontrolled: true }).then(l => {
    const c = l.find(x => x.url.startsWith(self.registration.scope));
    return c ? c.focus() : self.clients.openWindow(self.registration.scope);
  }));
});
