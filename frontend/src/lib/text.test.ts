import { describe, expect, it } from 'vitest';
import { textLength } from './text';

describe('textLength', () => {
  it('DBの char_length と同じく、コードポイントで数える', () => {
    expect(textLength('バレー')).toBe(3);
    // サロゲートペアの文字は1つ
    expect(textLength('𠮷')).toBe(1);
    expect(textLength('🏐')).toBe(1);
    // 複数のコードポイントからなる絵文字は、その数だけ数える（家族：7、肌の色つき：2）
    expect(textLength('👨‍👩‍👧‍👦')).toBe(7);
    expect(textLength('👍🏽')).toBe(2);
  });
});
