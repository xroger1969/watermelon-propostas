const test = require("node:test");
const assert = require("node:assert/strict");
const fs = require("node:fs");
const path = require("node:path");
const bridge = fs.readFileSync(path.join(__dirname, "../database/autovalor-whatsapp-fanout-20261213.sql"), "utf8");

test("independent WhatsApp fanout is disabled by default and changes no existing webhook", () => {
  assert.match(bridge, /enabled boolean NOT NULL DEFAULT false/);
  assert.match(bridge, /VALUES \(1, false\)/);
  assert.doesNotMatch(bridge, /CREATE OR REPLACE FUNCTION .*watermelon-whatsapp-webhook|CRM_OUTBOUND_ENABLED=true/i);
  assert.doesNotMatch(bridge, /\bDELETE FROM\b|\bTRUNCATE\b|\bDROP TABLE\b/i);
});

test("automotive routing is only for customer inbound, classified automotive and nonprivate records", () => {
  for (const required of [
    "m.channel='whatsapp'", "m.direction='inbound'", "m.is_private=false",
    "r.is_private=false", "c.is_private=false", "r.business_line='autovalor'",
    "m.whatsapp_message_id IS NOT NULL", "net.http_post(",
  ]) assert.ok(bridge.includes(required), required);
});

test("retry queue is idempotent and failures never break customer receipt", () => {
  assert.match(bridge, /PRIMARY KEY REFERENCES public\.watermelon_messages\(id\)/);
  assert.match(bridge, /ON CONFLICT DO NOTHING/);
  assert.match(bridge, /EXCEPTION WHEN OTHERS THEN RETURN NEW/);
  assert.match(bridge, /state='delivered'/);
  assert.match(bridge, /state='queued'/);
  assert.match(bridge, /attempts<10/);
});

test("payload is minimized: raw Meta data and outward replies are never forwarded", () => {
  assert.doesNotMatch(bridge, /'raw_payload'|'email'|'api_key'|'outbound'/);
  assert.match(bridge, /'message_text', v_record\.text_body/);
  assert.match(bridge, /bearer_token/);
  assert.match(bridge, /REVOKE ALL ON watermelon_private\.autovalor_whatsapp_bridge_config/);
});
