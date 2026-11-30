import type { AgeGroup } from './types';

/**
 * 生年月日と年代（docs/11の3-3・7-1、2026-11-30の決定）。
 * - 生年月日は登録のときに選び、本人と運営者だけが扱う。ほかの利用者・画面には年代だけを示す
 * - 年代は、表示するときに日本時間の今日の日付から計算する。誕生日を迎えたら自動で変わる
 * - 誕生日の当日に1歳加える。2月29日生まれは、うるう年でない年は3月1日に加える（DB の age() と同じ）
 * 本番では、DB の関数が同じ計算をする。画面の計算は表示と入力の確認のためだけのもの。
 */

/** 登録できる年齢（docs/11の7-1）。 */
export const REGISTRATION_MIN_AGE = 20;
/** 年のプルダウンに並べる年数（20歳になる年から、さかのぼって）。 */
export const BIRTH_YEAR_SPAN = 100;

const tokyoDate = new Intl.DateTimeFormat('en-CA', {
  timeZone: 'Asia/Tokyo',
  year: 'numeric',
  month: '2-digit',
  day: '2-digit',
});

export interface CalendarDate {
  year: number;
  month: number;
  day: number;
}

/** 日本時間の今日の日付。 */
export function tokyoToday(now: Date): CalendarDate {
  const [year = 0, month = 0, day = 0] = tokyoDate.format(now).split('-').map(Number);
  return { year, month, day };
}

export function daysInMonth(year: number, month: number) {
  return new Date(Date.UTC(year, month, 0)).getUTCDate();
}

/** 年・月・日から YYYY-MM-DD を作る。ない日付（2月30日など）は null。 */
export function toBirthdate({ year, month, day }: CalendarDate): string | null {
  if (![year, month, day].every(Number.isInteger)) return null;
  if (year < 1 || month < 1 || month > 12 || day < 1 || day > daysInMonth(year, month)) {
    return null;
  }
  return `${String(year).padStart(4, '0')}-${String(month).padStart(2, '0')}-${String(day).padStart(2, '0')}`;
}

/** YYYY-MM-DD を年・月・日に分ける。形やない日付は null。 */
export function parseBirthdate(value: string): CalendarDate | null {
  const match = /^(\d{4})-(\d{2})-(\d{2})$/.exec(value);
  if (!match) return null;
  const date = { year: Number(match[1]), month: Number(match[2]), day: Number(match[3]) };
  return toBirthdate(date) === value ? date : null;
}

/** 今日の時点の満年齢。 */
export function ageOn(birth: CalendarDate, today: CalendarDate) {
  const beforeBirthday =
    today.month < birth.month || (today.month === birth.month && today.day < birth.day);
  return today.year - birth.year - (beforeBirthday ? 1 : 0);
}

/** 生年月日から、今日の年代を計算する。20歳未満や、形の誤った値は null。 */
export function ageGroupOf(birthdate: string, now: Date): AgeGroup | null {
  const birth = parseBirthdate(birthdate);
  if (!birth) return null;
  const age = ageOn(birth, tokyoToday(now));
  if (age < 20) return null;
  if (age < 30) return 'twenties';
  if (age < 40) return 'thirties';
  if (age < 50) return 'forties';
  if (age < 60) return 'fifties';
  return 'sixtiesPlus';
}

/** 年のプルダウンの選択肢。20歳になる年から、新しい順。 */
export function birthYearOptions(now: Date) {
  const latest = tokyoToday(now).year - REGISTRATION_MIN_AGE;
  return Array.from({ length: BIRTH_YEAR_SPAN }, (_, index) => latest - index);
}

/** 生年月日の誤り。ない場合は undefined。未来の日付・選べる範囲の外も断る。 */
export function birthdateError(birthdate: string | null, now: Date) {
  const birth = birthdate === null ? null : parseBirthdate(birthdate);
  if (!birth) return '生年月日を選んでください。';
  const years = birthYearOptions(now);
  const oldest = years.at(-1) ?? 0;
  if (birth.year < oldest || birth.year > (years[0] ?? 0)) return '生年月日を選び直してください。';
  if (ageOn(birth, tokyoToday(now)) < REGISTRATION_MIN_AGE) {
    return '20歳以上の方だけが登録できます。';
  }
  return undefined;
}
