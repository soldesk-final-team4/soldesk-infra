import http from 'k6/http';
import exec from 'k6/execution';
import { check } from 'k6';

const base = (__ENV.BASE_URL || '').replace(/\/$/, '');
const token = __ENV.ACCESS_TOKEN || '';
const day = __ENV.TEST_DATE || '';
const rid = Number(__ENV.RESTAURANT_ID);
const mid = Number(__ENV.MENU_ID);
const duration = __ENV.DURATION || '20m';
const headers = { Authorization: `Bearer ${token}`, 'Content-Type': 'application/json' };
const workload = (fn, seconds) => ({ executor: 'constant-arrival-rate', exec: fn,
  rate: 1, timeUnit: `${seconds}s`, duration, preAllocatedVUs: 6, maxVUs: 16, gracefulStop: '15s' });
export const options = {
  scenarios: { readiness: workload('ready', 2), reads: workload('read', 2), writes: workload('write', 10) },
  thresholds: { dropped_iterations: ['count==0'] },
};
function log(kind, t, r, ok, extra = {}) {
  console.log('HA_EVENT ' + JSON.stringify({kind, start: new Date(t).toISOString(),
    end: new Date().toISOString(), code: r.status, ok, ms: r.timings.duration, ...extra}));
}
export function setup() {
  if (!/^https:\/\//.test(base) || !token || !/^\d{4}-\d{2}-\d{2}$/.test(day) ||
      !Number.isInteger(rid) || rid < 1 || !Number.isInteger(mid) || mid < 1) throw new Error('Missing/invalid test settings');
  const date = new Date(day + 'T00:00:00Z');
  const kst = new Date(Date.now() + 9*3600000).toISOString().slice(0,10);
  const days = (date.getTime() - Date.parse(kst + 'T00:00:00Z')) / 86400000;
  if (!Number.isFinite(days) || date.toISOString().slice(0,10) !== day || days < 1 || days > 83) throw new Error('TEST_DATE must be 1..83 days in the future (KST)');
  const me = http.get(`${base}/api/me`, {headers, timeout: '10s', redirects: 0});
  if (me.status !== 200 || !me.json('groups').includes('MEMBER')) throw new Error('MEMBER access token required');
  const r = http.get(`${base}/api/restaurants/${rid}`, {timeout: '10s', redirects: 0});
  if (r.status !== 200) throw new Error('Restaurant not accessible');
  const menu = r.json('menus').find(m => m.id === mid);
  if (!menu || !/^\d+(\.\d{1,2})?$/.test(String(menu.price))) throw new Error('Menu or price is invalid');
  console.log('HA_SETUP ' + JSON.stringify({test_date: day, restaurant_id: rid, menu_id: mid, unit_price: menu.price}));
  return { price: menu.price };
}
export function ready() {
  const t = Date.now(); const r = http.get(`${base}/api/ready`, {timeout:'10s', redirects:0, tags:{endpoint:'ready'}});
  let ok = false; try { ok = r.status === 200 && r.json('status') === 'ready'; } catch (_) {}
  check(r, {'ready valid': () => ok}); log('ready', t, r, ok);
}
export function read() {
  const t = Date.now(); const r = http.get(`${base}/api/restaurants/${rid}`, {timeout:'10s', redirects:0, tags:{endpoint:'read'}});
  let ok = false; try { ok = r.status === 200 && r.json('id') === rid; } catch (_) {}
  check(r, {'read valid': () => ok}); log('read', t, r, ok);
}
export function write(data) {
  const i = exec.scenario.iterationInTest;
  // 22 half-hour slots * 12 guest counts = 264 distinct keys per day.
  const d = Math.floor(i / 264);
  if (d >= 7) exec.test.abort('Reserved seven-day test key range exhausted');
  const visit = new Date(Date.parse(day + 'T00:00:00Z') + d*86400000).toISOString().slice(0,10);
  const minutes = 660 + (Math.floor(i/12) % 22)*30;
  const time = `${String(Math.floor(minutes/60)).padStart(2,'0')}:${String(minutes%60).padStart(2,'0')}`;
  const payload = {restaurant_id:rid, menu_id:mid, visit_date:visit, visit_time:time, guests:i%12+1};
  const t = Date.now();
  const r = http.post(`${base}/api/reservations`, JSON.stringify(payload), {headers, timeout:'10s', redirects:0, tags:{endpoint:'write'}});
  let id = null, ok = false;
  try { const b = r.json(); id = b.id || null; ok = r.status === 201 && Number.isInteger(id) && id > 0 &&
    b.restaurant_id === rid && b.visit_date === visit && b.visit_time === time && b.guests === payload.guests &&
    /^\d+(\.\d{1,2})?$/.test(String(b.unit_price)) &&
    Number(b.unit_price) === Number(data.price) && b.status === 'PENDING'; } catch (_) {}
  check(r, {'write confirmed': () => ok});
  log('write', t, r, ok, {...payload, id, unit_price:data.price, expected_status:'PENDING'});
  if (r.status === 401 || r.status === 403 || r.status === 429) exec.test.abort('Authentication/WAF/rate-limit error; do not classify as DB failure');
}
