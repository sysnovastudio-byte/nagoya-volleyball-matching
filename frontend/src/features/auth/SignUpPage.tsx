import { useState, type FormEvent, type ReactNode } from 'react';
import { Link, Navigate, useNavigate } from 'react-router';
import { Button } from '../../components/ui/Button';
import { FormField, INPUT_CLASS, RequiredMark } from '../../components/ui/FormField';
import { birthYearOptions, daysInMonth } from '../profiles/ageGroup';
import { AGREEMENT_VERSION, agreedDocuments, CONSENTS, type ConsentKey } from './agreements';
import { AuthLayout, DevNotice, FormError } from './AuthLayout';
import { BOT_CHECK_FAILED_MESSAGE, BOT_CHECK_PENDING_MESSAGE, useBotCheck } from './botCheck';
import {
  birthdateOfForm,
  checkSignUpForm,
  EMPTY_SIGN_UP_FORM,
  PASSWORD_MIN_LENGTH,
  type SignUpField,
  type SignUpFieldErrors,
  type SignUpFormValues,
} from './authRules';
import { AuthNotConnectedError } from './repository';
import { BotCheckFailedError } from './types';
import { useAuthRepository } from './repositoryContext';
import { useSession } from './sessionContext';

/** 誤りがあるときに、最初にフォーカスを移す順。 */
const FIELD_ORDER: SignUpField[] = [
  'email',
  'password',
  'birthdate',
  'termsAndPrivacy',
  'messageReview',
];

function fieldId(field: SignUpField) {
  return `signup-${field}`;
}

/**
 * SCR-002 新規登録（AUTH-01・CND-09）。送信すると SCR-003 へ移る。
 * 生年月日は年・月・日のプルダウンで選び、20歳未満は登録できない。相手には年代だけを示す（2026-11-30の決定）。
 * Bot対策（SAFE-10）は、置き場所と「未接続」の表示だけ。規約等は仮の文章で、版は開発用の日付（agreements.ts）。
 */
export function SignUpPage() {
  const session = useSession();
  if (session.status === 'ready' && session.viewer) return <Navigate replace to="/" />;
  return <SignUpForm />;
}

function SignUpForm() {
  const repository = useAuthRepository();
  const navigate = useNavigate();
  const [values, setValues] = useState<SignUpFormValues>(EMPTY_SIGN_UP_FORM);
  // 年の選択肢と年齢の判定に使う今日の日付。開いている間は変えない
  const [now] = useState(() => new Date());
  const [errors, setErrors] = useState<SignUpFieldErrors>({});
  const [validated, setValidated] = useState(false);
  const [submitting, setSubmitting] = useState(false);
  const [submitError, setSubmitError] = useState<string | null>(null);

  const update = (next: SignUpFormValues) => {
    setValues(next);
    // 一度送ろうとした後は、入力に合わせて誤りの表示を直す
    if (validated) setErrors(checkSignUpForm(next, now));
  };

  const bot = useBotCheck();

  const onSubmit = async (event: FormEvent<HTMLFormElement>) => {
    event.preventDefault();
    if (submitting) return;
    setSubmitError(null);
    const found = checkSignUpForm(values, now);
    const birthdate = birthdateOfForm(values);
    setErrors(found);
    setValidated(true);
    const first = FIELD_ORDER.find((field) => found[field]);
    if (first || birthdate === null) {
      document.getElementById(fieldId(first ?? 'birthdate'))?.focus();
      return;
    }
    if (!bot.ready) {
      setSubmitError(BOT_CHECK_PENDING_MESSAGE);
      return;
    }
    setSubmitting(true);
    try {
      const result = await repository.signUp({
        email: values.email.trim(),
        password: values.password,
        birthdate,
        agreements: agreedDocuments(values.agreements),
        captchaToken: bot.token,
      });
      if (result.status === 'confirmationSent') {
        // 戻る操作で、送信済みの入力画面に戻らないようにする
        await navigate('/signup/sent', { replace: true });
        return;
      }
      setSubmitError(
        result.reason === 'outdatedAgreement'
          ? '規約等が新しくなりました。画面を読み込み直して、内容を確かめてください。'
          : '入力の内容を確かめてください。',
      );
    } catch (error) {
      setSubmitError(
        error instanceof AuthNotConnectedError
          ? '今は登録できません。認証の仕組みに接続していません。'
          : error instanceof BotCheckFailedError
            ? BOT_CHECK_FAILED_MESSAGE
            : '登録できませんでした。通信の状態を確認して、もう一度お試しください。',
      );
    } finally {
      setSubmitting(false);
      bot.reset(); // トークンは1回だけ使える
    }
  };

  const setAgreement = (key: ConsentKey, checked: boolean) => {
    update({ ...values, agreements: { ...values.agreements, [key]: checked } });
  };

  return (
    <AuthLayout title="新規登録">
      {import.meta.env.DEV && (
        <DevNotice>
          <p>入力はどこにも送らず、メールも送りません。送信すると、メール認証の画面へ移ります。</p>
        </DevNotice>
      )}
      <p className="mb-4 text-muted">
        <RequiredMark required /> の項目は、入力が必要です。
      </p>

      <form
        noValidate
        aria-label="新規登録"
        onSubmit={(event) => {
          void onSubmit(event);
        }}
        className="flex flex-col gap-6"
      >
        <FormError message={submitError} />
        <FormField
          id={fieldId('email')}
          label="メールアドレス"
          required
          hint="認証メールを送ります。ほかの利用者には公開しません。"
          error={errors.email}
        >
          {(control) => (
            <input
              {...control}
              type="email"
              autoComplete="email"
              inputMode="email"
              value={values.email}
              onChange={(event) => {
                update({ ...values, email: event.target.value });
              }}
              className={INPUT_CLASS}
            />
          )}
        </FormField>

        <FormField
          id={fieldId('password')}
          label="パスワード"
          required
          hint={`${PASSWORD_MIN_LENGTH}文字以上。文字の種類は自由です。`}
          error={errors.password}
        >
          {(control) => (
            <input
              {...control}
              type="password"
              autoComplete="new-password"
              value={values.password}
              onChange={(event) => {
                update({ ...values, password: event.target.value });
              }}
              className={INPUT_CLASS}
            />
          )}
        </FormField>

        {/* 登録は20歳以上に限る（docs/11の7-1）。書類による確認はしない */}
        <BirthdateField
          now={now}
          values={values}
          error={errors.birthdate}
          onChange={(part) => {
            update({ ...values, ...part });
          }}
        />

        <fieldset className="flex flex-col gap-4">
          <legend className="mb-1 flex flex-wrap items-center gap-2 font-bold">
            規約等への同意
            <RequiredMark required />
          </legend>
          <p className="text-muted">
            2つの欄に、それぞれ同意が必要です。内容は開発中の仮の文章です（版：{AGREEMENT_VERSION}
            ）。
          </p>
          {CONSENTS.map((consent) => (
            <div key={consent.key} className="rounded-xl border border-line p-3">
              {consent.readLink && (
                // 入力中の内容を失わないよう、新しいタブで開く
                <a
                  href={consent.readLink.to}
                  target="_blank"
                  rel="noopener"
                  className="flex min-h-11 items-center font-bold text-main-strong underline"
                >
                  {consent.readLink.text}
                  <span className="sr-only">（新しいタブで開きます）</span>
                </a>
              )}
              <CheckboxField
                id={fieldId(consent.key)}
                checked={values.agreements[consent.key]}
                error={errors[consent.key]}
                accessibleLabel={consent.accessibleLabel}
                onChange={(checked) => {
                  setAgreement(consent.key, checked);
                }}
              >
                {consent.label}
              </CheckboxField>
            </div>
          ))}
        </fieldset>

        {bot.slot}
        <Button type="submit" disabled={submitting}>
          {submitting ? '登録しています' : '登録する'}
        </Button>
      </form>

      <p className="mt-6 border-t border-line pt-5">
        登録済みの方は{' '}
        <Link to="/login" className="font-bold text-main-strong underline">
          ログイン
        </Link>
      </p>
    </AuthLayout>
  );
}

type BirthdateParts = Pick<SignUpFormValues, 'birthYear' | 'birthMonth' | 'birthDay'>;

interface BirthdateFieldProps {
  now: Date;
  values: BirthdateParts;
  error: string | undefined;
  onChange: (part: Partial<BirthdateParts>) => void;
}

const MONTHS = Array.from({ length: 12 }, (_, index) => index + 1);
const SELECT_CLASS = `${INPUT_CLASS} w-auto`;

/** 生年月日の年・月・日のプルダウン。年と月に合わせて、日の選択肢を変える。 */
function BirthdateField({ now, values, error, onChange }: BirthdateFieldProps) {
  const id = fieldId('birthdate');
  const hintId = `${id}-hint`;
  const errorId = `${id}-error`;
  const describedBy = error ? `${errorId} ${hintId}` : hintId;
  // 年が未選択のときは、うるう年として29日まで並べる
  const year = values.birthYear === '' ? 2000 : Number(values.birthYear);
  const dayCount = values.birthMonth === '' ? 31 : daysInMonth(year, Number(values.birthMonth));
  const days = Array.from({ length: dayCount }, (_, index) => index + 1);
  // 年・月を変えて、選んでいた日がなくなったら、日を未選択に戻す
  const keepDay = (next: BirthdateParts) => {
    if (next.birthDay === '' || next.birthMonth === '') return next;
    const max = daysInMonth(
      next.birthYear === '' ? 2000 : Number(next.birthYear),
      Number(next.birthMonth),
    );
    return Number(next.birthDay) > max ? { ...next, birthDay: '' } : next;
  };
  const control = {
    'aria-describedby': describedBy,
    'aria-required': true,
    ...(error ? { 'aria-invalid': true } : {}),
  } as const;

  return (
    <fieldset className="flex flex-col gap-1">
      <legend className="mb-1 flex flex-wrap items-center gap-2 font-bold">
        生年月日
        <RequiredMark required />
      </legend>
      <p id={hintId} className="text-muted">
        20歳以上の方だけが登録できます。相手には20代・30代などの年代だけが表示されます。登録した後は変更できません。
      </p>
      <div className="flex flex-wrap items-center gap-x-2 gap-y-2">
        <label className="flex items-center gap-1">
          <select
            id={id}
            aria-label="生年月日の年"
            {...control}
            value={values.birthYear}
            onChange={(event) => {
              onChange(keepDay({ ...values, birthYear: event.target.value }));
            }}
            className={SELECT_CLASS}
          >
            <option value="">選ぶ</option>
            {birthYearOptions(now).map((option) => (
              <option key={option} value={option}>
                {option}
              </option>
            ))}
          </select>
          年
        </label>
        <label className="flex items-center gap-1">
          <select
            aria-label="生年月日の月"
            {...control}
            value={values.birthMonth}
            onChange={(event) => {
              onChange(keepDay({ ...values, birthMonth: event.target.value }));
            }}
            className={SELECT_CLASS}
          >
            <option value="">選ぶ</option>
            {MONTHS.map((option) => (
              <option key={option} value={option}>
                {option}
              </option>
            ))}
          </select>
          月
        </label>
        <label className="flex items-center gap-1">
          <select
            aria-label="生年月日の日"
            {...control}
            value={values.birthDay}
            onChange={(event) => {
              onChange({ birthDay: event.target.value });
            }}
            className={SELECT_CLASS}
          >
            <option value="">選ぶ</option>
            {days.map((option) => (
              <option key={option} value={option}>
                {option}
              </option>
            ))}
          </select>
          日
        </label>
      </div>
      <FieldError id={errorId} message={error} />
    </fieldset>
  );
}

interface CheckboxFieldProps {
  id: string;
  checked: boolean;
  /** 見える文言だけでは何に同意するかが分からない場合の、読み上げの文言 */
  accessibleLabel?: string;
  error: string | undefined;
  onChange: (checked: boolean) => void;
  children: ReactNode;
}

function CheckboxField({
  id,
  checked,
  accessibleLabel,
  error,
  onChange,
  children,
}: CheckboxFieldProps) {
  const errorId = `${id}-error`;
  return (
    <div className="flex flex-col gap-1">
      <label htmlFor={id} className="flex min-h-11 items-center gap-2 font-bold">
        <input
          id={id}
          type="checkbox"
          checked={checked}
          aria-label={accessibleLabel}
          aria-invalid={error ? true : undefined}
          aria-describedby={error ? errorId : undefined}
          onChange={(event) => {
            onChange(event.target.checked);
          }}
          className="size-5 shrink-0"
        />
        {children}
      </label>
      <FieldError id={errorId} message={error} />
    </div>
  );
}

function FieldError({ id, message }: { id: string; message: string | undefined }) {
  if (!message) return null;
  return (
    <p id={id} className="font-bold text-danger">
      {message}
    </p>
  );
}
