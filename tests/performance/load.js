// 초당 요청 수(RPS)를 기준으로 부하를 발생시키는 방식
// k6가 필요한 가상 사용자 수를 자동으로 조절
import http from 'k6/http';
import { check } from 'k6';

const BASE_URL =
    __ENV.BASE_URL || 'https://soldeskdj.store';

const TARGET =
    __ENV.TARGET || '/api/restaurants';

const RATE = Number(__ENV.RATE || 1);

export const options = {
    scenarios: {
        performance: {
            executor: 'constant-arrival-rate',

            rate: RATE,
            timeUnit: '1s',

            duration: __ENV.DURATION || '3m',

            preAllocatedVUs: Number(__ENV.PRE_ALLOCATED_VUS || 10),
            maxVUs: Number(
                __ENV.MAX_VUS || __ENV.PRE_ALLOCATED_VUS || 10
            ),
        },
    },

    thresholds: {
        http_req_failed: ['rate<0.01'],
        http_req_duration: ['p(95)<1000'],
        checks: ['rate>0.99'],
        dropped_iterations: ['count==0'],
    },
};

export default function () {
    const response = http.get(
        `${BASE_URL}${TARGET}`,
        {
            timeout: '10s',
            redirects: 0,
        }
    );

    let valid = response.status === 200;

    try {
        if (TARGET === '/api/restaurants') {
            valid = valid &&
                Array.isArray(response.json());
        }

        if (TARGET === '/api/ready') {
            valid = valid &&
                response.json('status') === 'ready';
        }

        if (TARGET === '/api/health') {
            valid = valid &&
                response.json('status') === 'ok';
        }
    } catch (_) {
        valid = false;
    }

    check(response, {
        'valid service response': () => valid,
    });
}