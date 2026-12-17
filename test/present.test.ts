import { test } from 'node:test';
import assert from 'node:assert/strict';
import { make2DPresenter, makeGLPresenter } from '../lib/present.ts';
import type { CommitEvent } from '../lib/engine.ts';
import { installFakeDom } from './fake-dom.ts';

test('ImageData gets straight alpha for both packed and borrowed pixels without changing either', () => {
  const dom = installFakeDom();
  try {
    const canvas = dom.document.createElement('canvas');
    const presenter = make2DPresenter(canvas);
    const show = (format: string, data: number[]) => {
      const pixels = new Uint8Array(data);
      presenter.present({
        format, pixels, width: 3, height: 1, stride: 12, damage: new Int32Array([0, 0, 3, 1]),
      } as CommitEvent);
      assert.deepEqual([...pixels], data);
      return [...canvas.puts.at(-1)[0].data];
    };
    const rgba = [11, 22, 33, 255, 128, 64, 0, 128, 0, 0, 0, 0];
    const bgra = [33, 22, 11, 255, 0, 64, 128, 128, 0, 0, 0, 0];
    const straight = [11, 22, 33, 255, 255, 128, 0, 128, 0, 0, 0, 0];
    assert.deepEqual(show('rgba', rgba), straight);
    assert.deepEqual(show('bgra', bgra), straight);
    assert.deepEqual(show('bgrx', bgra), [11, 22, 33, 255, 128, 64, 0, 255, 0, 0, 0, 255]);
    presenter.dispose();
  } finally { dom.uninstall(); }
});

test('a full update replaces the GL texture and a partial update preserves the rest', () => {
  const uploads: unknown[][] = [];
  const gl = new Proxy({
    isContextLost() { return false; },
    texImage2D(...args: unknown[]) {
      const data = args.at(-1) as Uint8Array | null;
      if (data?.buffer instanceof SharedArrayBuffer) throw new TypeError('shared view');
      uploads.push(['full', args[3], args[4], data && [...data]]);
    },
    texSubImage2D(...args: unknown[]) {
      uploads.push(['rect', ...args.slice(2, 6), [...args.at(-1) as Uint8Array]]);
    },
  }, { get(target, prop) { return Reflect.get(target, prop) ?? (() => true); } });
  const canvas = Object.assign(new EventTarget(), { getContext: () => gl });
  const p = makeGLPresenter(canvas as unknown as HTMLCanvasElement, () => {}, () => {})!;
  const image = Uint8Array.from({ length: 16 }, (_, i) => i);
  const shared = new Uint8Array(new SharedArrayBuffer(16));
  shared.set(image);
  const present = (damage: number[], pixels = shared, stride = 8, format: 'bgrx' | 'rgba' = 'bgrx') =>
    p.present({ width: 2, height: 2, stride, damage: Int32Array.from(damage), pixels, format } as CommitEvent);
  present([0, 0, 2, 2]); // shared view refused, upload a private copy
  present([0, 0, 2, 2]);
  present([1, 0, 1, 2]);
  const padded = new Uint8Array(new SharedArrayBuffer(19));
  padded.set(image.subarray(0, 8));
  padded.set(image.subarray(8), 11);
  present([0, 0, 2, 2], padded, 11);
  present([0, 0, 1, 1], shared.subarray(8, 12), 0, 'rgba'); // format switch
  assert.deepEqual(uploads, [
    ['full', 2, 2, [...image]], ['full', 2, 2, [...image]],
    ['rect', 1, 0, 1, 2, [4, 5, 6, 7, 12, 13, 14, 15]],
    ['full', 2, 2, [...image]], ['full', 2, 2, null],
    ['rect', 0, 0, 1, 1, [8, 9, 10, 11]],
  ]);
  p.dispose();
});

test('a rejected image upload preserves the raw texture for the next partial update', () => {
  let raw = 0, rects = 0, premultiply = false;
  const gl = new Proxy({
    isContextLost() { return false; },
    UNPACK_PREMULTIPLY_ALPHA_WEBGL: 0x9241,
    pixelStorei(key: number, val: boolean) { if (key === 0x9241) premultiply = val; },
    texImage2D(...args: unknown[]) {
      if (args.length === 6) {
        assert.ok(premultiply);
        throw new TypeError('closed ImageBitmap');
      }
      raw++;
    },
    texSubImage2D() { rects++; assert.equal(premultiply, false); },
  }, { get(target, prop) { return Reflect.get(target, prop) ?? (() => true); } });
  const canvas = Object.assign(new EventTarget(), { getContext: () => gl });
  const p = makeGLPresenter(canvas as unknown as HTMLCanvasElement, () => {}, () => {})!;
  const c = { width: 2, height: 2, stride: 8, pixels: new Uint8Array(16), format: 'bgra',
    damage: Int32Array.of(0, 0, 2, 2) } as CommitEvent;
  p.present(c);
  assert.throws(() => p.present({ ...c, format: 'gpu', image: {} } as CommitEvent), /closed ImageBitmap/);
  p.present({ ...c, damage: Int32Array.of(0, 0, 1, 1) });
  assert.equal(raw, 1);
  assert.equal(rects, 1);
  p.dispose();
});

test('only an unexpected WebGL context loss downgrades the view', async () => {
  const canvas = new EventTarget();
  const lose = () => canvas.dispatchEvent(new Event('webglcontextlost', { cancelable: true }));
  const gl = new Proxy({ getExtension: () => ({ loseContext: () => queueMicrotask(lose) }) }, {
    get(target, prop) { return Reflect.get(target, prop) ?? (() => true); },
  });
  let downgraded = 0;
  const presenter = () => makeGLPresenter(
    Object.assign(canvas, { getContext: () => gl }) as unknown as HTMLCanvasElement,
    () => {}, () => { downgraded++; },
  )!;
  presenter().dispose();
  await Promise.resolve();
  assert.equal(downgraded, 0);
  const open = presenter();
  assert.equal(lose(), false);
  assert.equal(downgraded, 1);
  open.dispose();
  await Promise.resolve();
  assert.equal(downgraded, 1);
});
