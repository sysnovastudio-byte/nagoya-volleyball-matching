/**
 * 文字数。DBの char_length と同じく、コードポイントで数える（2026-11-30 ユーザーの決定）。
 * 1つの絵文字でも、複数のコードポイントからなるもの（家族・肌の色つきなど）は、その数だけ数える。
 */
export function textLength(value: string) {
  return Array.from(value).length;
}
