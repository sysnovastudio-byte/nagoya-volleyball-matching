import { describe, expect, it } from 'vitest';
import { agreedDocuments, CONSENTS } from './agreements';
import {
  birthdateOfForm,
  checkSignInForm,
  checkSignUpForm,
  EMPTY_SIGN_UP_FORM,
  isEmailFormat,
} from './authRules';

/** 2026-11-30 正午（日本時間） */
const NOW = new Date('2026-11-30T03:00:00Z');

const VALID = {
  ...EMPTY_SIGN_UP_FORM,
  email: 'test@example.com',
  password: 'abcdefghij',
  birthYear: '2000',
  birthMonth: '6',
  birthDay: '15',
  agreements: { termsAndPrivacy: true, messageReview: true },
};

describe('メールアドレスの形式', () => {
  it.each(['test@example.com', 'a.b+c@sub.example.jp'])('%s は受け付ける', (value) => {
    expect(isEmailFormat(value)).toBe(true);
  });

  it.each([
    '',
    'test',
    'test@',
    '@example.com',
    'test@example',
    'te st@example.com',
    'a@b@c.com',
    `${'a'.repeat(250)}@example.com`,
  ])('%s は受け付けない', (value) => {
    expect(isEmailFormat(value)).toBe(false);
  });
});

describe('ログインの入力', () => {
  it('形式だけを確かめ、パスワードの長さは示さない', () => {
    expect(checkSignInForm({ email: 'test@example.com', password: 'short' })).toEqual({});
    expect(checkSignInForm({ email: 'test', password: '' })).toEqual({
      email: 'メールアドレスの形式で入力してください。',
      password: 'パスワードを入力してください。',
    });
  });
});

describe('新規登録の入力', () => {
  it('正しい入力では誤りがない', () => {
    expect(checkSignUpForm(VALID, NOW)).toEqual({});
  });

  it('パスワードは10文字以上。文字の種類は問わない', () => {
    expect(checkSignUpForm({ ...VALID, password: 'abcdefghi' }, NOW).password).toBeDefined();
    expect(checkSignUpForm({ ...VALID, password: 'ああああああああああ' }, NOW)).toEqual({});
  });

  it('同意の欄は2つで、最初はすべて未選択', () => {
    expect(CONSENTS.map((item) => item.label)).toEqual([
      '同意する',
      '通報されたメッセージを、運営者が確認することに同意する',
    ]);
    expect(CONSENTS.map((item) => item.accessibleLabel)).toEqual([
      '利用規約・プライバシーポリシーに同意する',
      '通報されたメッセージを、運営者が確認することに同意する',
    ]);
    expect(Object.values(EMPTY_SIGN_UP_FORM.agreements)).toEqual([false, false]);
    expect([EMPTY_SIGN_UP_FORM.birthYear, EMPTY_SIGN_UP_FORM.birthMonth]).toEqual(['', '']);
  });

  it('同意は欄ごとに確かめる', () => {
    for (const key of ['termsAndPrivacy', 'messageReview'] as const) {
      const errors = checkSignUpForm(
        { ...VALID, agreements: { ...VALID.agreements, [key]: false } },
        NOW,
      );
      expect(Object.keys(errors)).toEqual([key]);
    }
  });

  it('同意は文書ごとに、版を付けて記録する', () => {
    expect(agreedDocuments({ termsAndPrivacy: true, messageReview: true })).toEqual([
      { document: 'terms', version: '2000-01-01' },
      { document: 'privacy', version: '2000-01-01' },
      { document: 'message_review', version: '2000-01-01' },
    ]);
    expect(agreedDocuments({ termsAndPrivacy: false, messageReview: true })).toEqual([
      { document: 'message_review', version: '2000-01-01' },
    ]);
  });

  it('生年月日を選ばないと登録できない', () => {
    expect(checkSignUpForm({ ...VALID, birthDay: '' }, NOW)).toEqual({
      birthdate: '生年月日を選んでください。',
    });
  });

  it('20歳の誕生日を迎えていれば登録できる。前日までは登録できない', () => {
    const born = (day: string) => ({
      ...VALID,
      birthYear: '2006',
      birthMonth: '11',
      birthDay: day,
    });
    expect(checkSignUpForm(born('30'), NOW)).toEqual({});
    expect(checkSignUpForm(born('29'), NOW)).toEqual({});
    expect(checkSignUpForm({ ...born('1'), birthMonth: '12' }, NOW)).toEqual({
      birthdate: '20歳以上の方だけが登録できます。',
    });
  });

  it('ない日付（2月30日など）は登録できない', () => {
    expect(
      checkSignUpForm({ ...VALID, birthYear: '2001', birthMonth: '2', birthDay: '29' }, NOW),
    ).toEqual({ birthdate: '生年月日を選んでください。' });
    expect(birthdateOfForm({ birthYear: '2000', birthMonth: '2', birthDay: '29' })).toBe(
      '2000-02-29',
    );
  });
});
