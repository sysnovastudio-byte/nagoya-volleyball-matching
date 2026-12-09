import '@testing-library/jest-dom/vitest';
import { cleanup } from '@testing-library/react';
import { afterEach, vi } from 'vitest';

// jsdomは画面のスクロールに対応していない
vi.stubGlobal('scrollTo', () => undefined);

afterEach(() => {
  cleanup();
});

// 画面の試験の userEvent は setup({ delay: null }) で作る。1文字ごとに待たないため、重い画面でも時間切れにならない（docs/13 の8-1 の #9）
