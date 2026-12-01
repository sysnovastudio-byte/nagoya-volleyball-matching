import { describe, expect, it } from 'vitest';
import { hasVisibleText, removeInvisibleChars, textLength } from './text';

describe('textLength', () => {
  it('DBの char_length と同じく、コードポイントで数える', () => {
    expect(textLength('バレー')).toBe(3);
    // サロゲートペアの文字は1つ
    expect(textLength('𠮷')).toBe(1);
    expect(textLength('🏐')).toBe(1);
    // 複数のコードポイントからなる絵文字は、その数だけ数える（家族：7、肌の色つき：2）
    expect(textLength('👨\u{200D}👩\u{200D}👧\u{200D}👦')).toBe(7);
    expect(textLength('👍🏽')).toBe(2);
  });
});

describe('hasVisibleText', () => {
  it.each([
    '',
    ' ',
    '\u{3000}',
    '\t\n\r',
    '\u{00A0}',
    '\u{200B}',
    '\u{200D}\u{200E}\u{200F}',
    '\u{202E}',
    '\u{2066}\u{2069}',
    '\u{FEFF}',
    '\u0007',
    '\u0085',
    '\u{3000}\u{200B} ',
  ])('見えない文字だけ（%j）は false', (value) => {
    expect(hasVisibleText(value)).toBe(false);
  });

  it.each(['a', ' a ', '\u{3000}バレー\u{3000}', '\u{200B}あ', '🏐', '・'])(
    '見える文字がある（%j）は true',
    (value) => {
      expect(hasVisibleText(value)).toBe(true);
    },
  );
});

describe('removeInvisibleChars', () => {
  it('空白・ゼロ幅の文字・表示方向の印をすべて除く', () => {
    expect(removeInvisibleChars(' 運\u{200B}営\u{3000}\u{202E} ')).toBe('運営');
  });
});
