/**
 * 文字数。DBの char_length と同じく、コードポイントで数える（2026-11-30 ユーザーの決定）。
 * 1つの絵文字でも、複数のコードポイントからなるもの（家族・肌の色つきなど）は、その数だけ数える。
 */
export function textLength(value: string) {
  return Array.from(value).length;
}

/**
 * 見えない文字の一覧。DB の private.has_visible_text・private.normalize_nickname と同じ一覧にする
 * （docs/06の4章の冒頭、2026-11-30 ユーザーの決定）。変えるときは supabase/schemas/03_common.sql も直す。
 * - U+0000〜U+0020：制御文字と半角空白（タブ・改行を含む）
 * - U+007F〜U+00A0：制御文字と改行しない空白
 * - U+1680・U+180E：オガム文字の空白、モンゴル語の母音区切り
 * - U+2000〜U+200F：各種の空白、ゼロ幅の文字、表示方向の印（LRM・RLM）
 * - U+2028〜U+202F：行・段落の区切り、表示方向の埋め込み・上書き、狭い空白
 * - U+205F〜U+206F：中くらいの空白、単語結合子、表示方向の分離など
 * - U+3000：全角空白
 * - U+FEFF：ゼロ幅の改行しない空白（BOM）
 * JS の \s の文字はすべて含む。
 */
export const INVISIBLE_CHARS =
  // eslint-disable-next-line no-control-regex -- 制御文字を見えない文字として除くため
  /[\u{0000}-\u{0020}\u{007F}-\u{00A0}\u{1680}\u{180E}\u{2000}-\u{200F}\u{2028}-\u{202F}\u{205F}-\u{206F}\u{3000}\u{FEFF}]/gu;

/** 見えない文字（INVISIBLE_CHARS）のほかに、1文字以上あるか。空白だけ・ゼロ幅の文字だけは false。 */
export function hasVisibleText(value: string) {
  return removeInvisibleChars(value) !== '';
}

/** 見えない文字（INVISIBLE_CHARS）をすべて除く。 */
export function removeInvisibleChars(value: string) {
  return value.replace(INVISIBLE_CHARS, '');
}
