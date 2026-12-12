self.addEventListener('push', event => {
  let intent;
  try {
    const message = event.data?.json();
    if (typeof message?.intent_id === 'string' && message.intent_id) intent = message.intent_id;
  } catch {
    // An unreadable payload still displays a generic notification.
  }
  event.waitUntil(self.registration.showNotification('Harklight', {
    body: 'An agent has a question.',
    data: { intent },
  }));
});

self.addEventListener('notificationclick', event => {
  event.notification.close();
  const inbox = new URL('/inbox', self.location.origin);
  const intent = event.notification.data?.intent;
  if (typeof intent === 'string' && intent) inbox.searchParams.set('notification', intent);
  event.waitUntil(self.clients.openWindow(inbox.href));
});
