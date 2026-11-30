import { describe, expect, it } from 'vitest';
import {
  ageGroupOf,
  birthdateError,
  birthYearOptions,
  parseBirthdate,
  tokyoToday,
} from './ageGroup';

/** 日本時間の日付の正午 */
const jst = (date: string) => new Date(`${date}T12:00:00+09:00`);

describe('年代の計算', () => {
  it.each([
    ['1996-12-01', 'twenties'],
    ['1996-11-30', 'thirties'],
    ['1987-01-01', 'thirties'],
    ['1986-11-30', 'forties'],
    ['1976-11-30', 'fifties'],
    ['1966-11-30', 'sixtiesPlus'],
    ['1930-01-01', 'sixtiesPlus'],
  ])('%s 生まれは、2026-11-30 に %s', (birthdate, group) => {
    expect(ageGroupOf(birthdate, jst('2026-11-30'))).toBe(group);
  });

  it('誕生日を迎えると、自動で年代が変わる', () => {
    expect(ageGroupOf('1997-03-10', jst('2027-03-09'))).toBe('twenties');
    expect(ageGroupOf('1997-03-10', jst('2027-03-10'))).toBe('thirties');
  });

  it('日付は日本時間で数える', () => {
    // 2027-03-09 15:00（UTC）は、日本時間の 2027-03-10 0:00
    expect(ageGroupOf('1997-03-10', new Date('2027-03-09T14:59:59Z'))).toBe('twenties');
    expect(ageGroupOf('1997-03-10', new Date('2027-03-09T15:00:00Z'))).toBe('thirties');
  });

  it('2月29日生まれは、うるう年でない年は3月1日に1歳加える', () => {
    expect(ageGroupOf('1996-02-29', jst('2026-02-28'))).toBe('twenties');
    expect(ageGroupOf('1996-02-29', jst('2026-03-01'))).toBe('thirties');
  });

  it('20歳未満や、形の誤った値は計算しない', () => {
    expect(ageGroupOf('2006-12-01', jst('2026-11-30'))).toBeNull();
    expect(ageGroupOf('2001-02-29', jst('2026-11-30'))).toBeNull();
    expect(ageGroupOf('2000/01/01', jst('2026-11-30'))).toBeNull();
  });
});

describe('生年月日の入力', () => {
  const now = jst('2026-11-30');

  it('年の選択肢は、20歳になる年から100年分', () => {
    const years = birthYearOptions(now);
    expect(years[0]).toBe(2006);
    expect(years.at(-1)).toBe(1907);
  });

  it('範囲の外・ない日付は断る', () => {
    expect(birthdateError(null, now)).toBe('生年月日を選んでください。');
    expect(birthdateError('1906-12-31', now)).toBe('生年月日を選び直してください。');
    expect(birthdateError('2010-01-01', now)).toBe('生年月日を選び直してください。');
    expect(birthdateError('2006-11-30', now)).toBeUndefined();
    expect(birthdateError('2006-12-01', now)).toBe('20歳以上の方だけが登録できます。');
  });

  it('YYYY-MM-DD の形だけを読む', () => {
    expect(parseBirthdate('2000-02-29')).toEqual({ year: 2000, month: 2, day: 29 });
    expect(parseBirthdate('2000-2-9')).toBeNull();
    expect(parseBirthdate('2000-13-01')).toBeNull();
  });

  it('今日の日付は日本時間', () => {
    expect(tokyoToday(new Date('2026-11-30T15:00:00Z'))).toEqual({ year: 2026, month: 12, day: 1 });
  });
});
