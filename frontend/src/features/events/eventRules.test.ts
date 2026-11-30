import { describe, expect, it } from 'vitest';
import { checkPhotos, checkWebsiteUrl, websiteDomain } from './eventRules';
import { pageNumbers } from './Pagination';

describe('サークルのホームページのURL', () => {
  it.each([
    'https://example.com',
    'https://www.example.com/circle?id=1#top',
    'https://サークル.example.jp/',
  ])('%s は受け付ける', (url) => {
    expect(checkWebsiteUrl(url)).toBeUndefined();
  });

  it.each([
    'http://example.com',
    'javascript:alert(1)',
    'https://user:pass@example.com',
    'https://example.com@evil.example',
    'https://localhost',
    'https:// example.com',
    'example.com',
    'ftp://example.com',
  ])('%s は断る', (url) => {
    expect(checkWebsiteUrl(url)).toBe('「https://」で始まるURLを入力してください。');
  });

  it('空は任意として通す。500文字を超えると断る', () => {
    expect(checkWebsiteUrl(null)).toBeUndefined();
    expect(checkWebsiteUrl(`https://example.com/${'a'.repeat(500)}`)).toBe(
      '500文字以内で入力してください。',
    );
  });

  it('表示はドメイン名だけ。先頭の www. は省く', () => {
    expect(websiteDomain('https://www.example.com/circle')).toBe('example.com');
    expect(websiteDomain('https://club.example.org/')).toBe('club.example.org');
    expect(websiteDomain('http://example.com')).toBeNull();
  });
});

describe('写真の枚数と同意', () => {
  it('3枚まで。写真があるときは同意が必須', () => {
    expect(checkPhotos(0, false)).toBeUndefined();
    expect(checkPhotos(1, false)).toBe('写っている人の同意を得ていることを確認してください。');
    expect(checkPhotos(3, true)).toBeUndefined();
    expect(checkPhotos(4, true)).toBe('写真は3枚までです。');
  });
});

describe('ページ番号', () => {
  it('最初・最後と今のページの前後を示し、間は省く', () => {
    expect(pageNumbers(1, 1)).toEqual([1]);
    expect(pageNumbers(1, 3)).toEqual([1, 2, 3]);
    expect(pageNumbers(5, 10)).toEqual([1, 'gap', 4, 5, 6, 'gap', 10]);
    expect(pageNumbers(10, 10)).toEqual([1, 'gap', 9, 10]);
  });
});
