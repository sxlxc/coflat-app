import { expect, test } from "bun:test";
import { Bridge, type NativeMessage } from "./bridge";

test("save barrier waits for ordered revision acknowledgements", async () => {
  const received: NativeMessage[] = [];
  const bridge = new Bridge("document", async (message) => {
    await new Promise((resolve) => setTimeout(resolve, 5));
    received.push(message);
  });
  void bridge.change([{ from: 0, to: 0, insert: "😀" }]);
  void bridge.change([{ from: 2, to: 2, insert: " next" }]);
  await bridge.flush();
  expect(received.map((message) => message.baseRevision)).toEqual([0, 1]);
  expect(bridge.revision).toBe(2);
});

test("failed delivery blocks later edits until snapshot resynchronization", async () => {
  const received: NativeMessage[] = [];
  let fail = true;
  const bridge = new Bridge("document", async (message) => {
    received.push(message);
    if (fail) throw new Error("revision gap");
  });
  await expect(bridge.change([])).rejects.toThrow("revision gap");
  await expect(bridge.change([])).rejects.toThrow("revision gap");
  await expect(bridge.flush()).rejects.toThrow("revision gap");
  expect(received).toHaveLength(1);
  fail = false;
  await bridge.resynchronize("complete text");
  await bridge.change([{ from: 13, to: 13, insert: "!" }]);
  await bridge.flush();
  expect(received.at(-1)?.baseRevision).toBe(2);
});

test("edits during resynchronization follow its captured revision", async () => {
  const messages: NativeMessage[] = [];
  const bridge = new Bridge("a", async (message) => {
    await new Promise((resolve) => setTimeout(resolve, 2));
    messages.push(message);
  });
  const synchronized = bridge.resynchronize("hello");
  const changed = bridge.change([{ from: 5, to: 5, insert: "!" }]);
  await Promise.all([synchronized, changed]);
  expect(messages[0]?.revision).toBe(0);
  expect(messages[1]?.baseRevision).toBe(0);
  expect(messages[1]?.revision).toBe(1);
});
