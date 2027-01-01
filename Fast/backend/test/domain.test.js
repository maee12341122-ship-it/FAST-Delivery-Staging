import test from 'node:test';
import assert from 'node:assert/strict';
import { calculateDeliveryFee, canTransition, haversineKm, resolveClientOrderRequestKey } from '../src/domain.js';

test('distance is zero for equal coordinates', () => {
  assert.equal(haversineKm(13.5795, 44.0209, 13.5795, 44.0209), 0);
});

test('distance rejects invalid coordinates', () => {
  assert.equal(haversineKm(120, 44, 13, 44), null);
});

test('delivery fee rounds distance upward and applies configured rate', () => {
  assert.equal(calculateDeliveryFee(1.1, 500, 100), 700);
  assert.equal(calculateDeliveryFee(null, 500, 100), 500);
});

test('order flow prevents skipping dispatch and delivery before collection', () => {
  assert.equal(canTransition('ready', 'assigned'), true);
  assert.equal(canTransition('ready', 'delivered'), false);
  assert.equal(canTransition('on_the_way', 'delivered'), true); // API additionally requires cash collection.
  assert.equal(canTransition('delivered', 'pending'), false);
});

test('order idempotency accepts the current Flutter request id field', () => {
  assert.equal(
    resolveClientOrderRequestKey({ client_request_id: '  req-123456  ' }),
    'req-123456',
  );
});

test('order idempotency keeps compatibility with older backend key names', () => {
  assert.equal(resolveClientOrderRequestKey({ client_request_key: 'legacy-123' }), 'legacy-123');
  assert.equal(resolveClientOrderRequestKey({ idempotency_key: 'older-456' }), 'older-456');
});

test('order idempotency ignores empty and malformed payloads', () => {
  assert.equal(resolveClientOrderRequestKey({ client_request_id: '   ', client_request_key: '' }), null);
  assert.equal(resolveClientOrderRequestKey(null), null);
});
