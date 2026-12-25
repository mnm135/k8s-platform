import http from 'k6/http';
import { check } from 'k6';

const BASE_URL = __ENV.BASE_URL || 'https://orders.platform.localhost';
const RATE = parseInt(__ENV.RATE || '20', 10);
const DURATION = __ENV.DURATION || '1m';

const hosts = {};
if (__ENV.GATEWAY_ADDR) {
  const hostname = BASE_URL.match(/^https?:\/\/([^/:]+)/)[1];
  hosts[`${hostname}:443`] = __ENV.GATEWAY_ADDR;
}

export const options = {
  hosts,
  scenarios: {
    create_orders: {
      executor: 'constant-arrival-rate',
      exec: 'createOrder',
      rate: RATE,
      timeUnit: '1s',
      duration: DURATION,
      preAllocatedVUs: 20,
      maxVUs: 200,
    },
    list_orders: {
      executor: 'constant-arrival-rate',
      exec: 'listOrders',
      rate: Math.max(1, Math.floor(RATE / 4)),
      timeUnit: '1s',
      duration: DURATION,
      preAllocatedVUs: 5,
      maxVUs: 50,
    },
  },
  thresholds: {
    http_req_failed: ['rate<0.01'],
    'http_req_duration{name:create}': ['p(95)<500'],
    'http_req_duration{name:list}': ['p(95)<300'],
    checks: ['rate>0.99'],
  },
};

export function createOrder() {
  const res = http.post(
    `${BASE_URL}/api/orders`,
    JSON.stringify({ item: `k6-${__VU}-${__ITER}` }),
    { headers: { 'Content-Type': 'application/json' }, tags: { name: 'create' } },
  );
  check(res, {
    'create: status 201': (r) => r.status === 201,
    'create: has id': (r) => r.status === 201 && r.json('id') > 0,
  });
}

export function listOrders() {
  const res = http.get(`${BASE_URL}/api/orders`, { tags: { name: 'list' } });
  check(res, { 'list: status 200': (r) => r.status === 200 });
}
