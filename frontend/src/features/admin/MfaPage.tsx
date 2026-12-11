import { useState, type FormEvent } from 'react';
import { Navigate, useNavigate } from 'react-router';
import { NotFoundPage } from '../../app/NotFoundPage';
import { useDocumentTitle } from '../../app/useDocumentTitle';
import { useResource } from '../../app/useResource';
import { Button } from '../../components/ui/Button';
import { FormField, INPUT_CLASS } from '../../components/ui/FormField';
import { StatusMessage } from '../../components/ui/StatusMessage';
import { loginPath } from '../auth/loginRedirect';
import { useAuthRepository } from '../auth/repositoryContext';
import { useSession } from '../auth/sessionContext';
import type { TotpEnrollment } from '../auth/types';
import { LoadError, Loading } from './AdminParts';

const FAILED = '確かめられませんでした。通信の状態を確認して、もう一度お試しください。';

/**
 * 認証アプリ（TOTP）の登録と確認（docs/11の4-1）。管理の画面は多要素認証済み（aal2）でないと使えない。
 * 管理者の付け方の手順2（権限を付ける前に、プロフィールのないアカウントで登録する）でも使うため、
 * 管理者と、プロフィールのない利用中の人だけが開ける。入口は「多要素認証が必要です」の案内だけ
 * （一般の利用者向けの機能ではないため、設定には出さない）。
 */
export function MfaPage() {
  useDocumentTitle('認証アプリ');
  const session = useSession();
  const repository = useAuthRepository();
  const { result, retry } = useResource('totp-factor', () => repository.getTotpFactorId());

  if (session.status === 'loading') return <Loading />;
  const { viewer } = session;
  if (!viewer) return <Navigate replace to={loginPath('/settings/mfa')} />;
  if (viewer.status !== 'active' || (viewer.role !== 'admin' && viewer.profile !== null))
    return <NotFoundPage />;
  if (result.status === 'loading') return <Loading />;
  if (result.status === 'error') return <LoadError onRetry={retry} />;

  return (
    <div className="mx-auto w-full max-w-160 px-4 py-6">
      <h1 className="mb-4 text-2xl font-bold">認証アプリ</h1>
      {result.value === null ? (
        <Enroll isAdmin={viewer.role === 'admin'} />
      ) : (
        <Verify factorId={result.value} isAdmin={viewer.role === 'admin'} />
      )}
    </div>
  );
}

/** 認証アプリを登録し、表示された数字で確かめる。 */
function Enroll({ isAdmin }: { isAdmin: boolean }) {
  const repository = useAuthRepository();
  const [enrollment, setEnrollment] = useState<TotpEnrollment | null>(null);
  const [busy, setBusy] = useState(false);
  const [error, setError] = useState<string | null>(null);

  if (enrollment) {
    return (
      <div className="flex flex-col gap-4">
        <p>
          認証アプリで次の QR コードを読み取ってください。読み取れない場合は、鍵を入力してください。
        </p>
        <img
          src={enrollment.qrCode}
          alt="認証アプリに読み込ませる QR コード"
          width={160}
          height={160}
          className="self-start rounded-lg bg-white"
        />
        <p>
          鍵：<code className="break-all">{enrollment.secret}</code>
        </p>
        <CodeForm factorId={enrollment.factorId} isAdmin={isAdmin} />
      </div>
    );
  }

  return (
    <div className="flex flex-col gap-4">
      <p>管理の画面を使うには、認証アプリ（TOTP）の登録が必要です。</p>
      {error && (
        <p role="alert" className="font-bold text-danger">
          {error}
        </p>
      )}
      <Button
        disabled={busy}
        onClick={() => {
          setBusy(true);
          setError(null);
          repository.enrollTotp().then(setEnrollment, () => {
            setBusy(false);
            setError('登録を始められませんでした。通信の状態を確認して、もう一度お試しください。');
          });
        }}
      >
        認証アプリを登録する
      </Button>
    </div>
  );
}

function Verify({ factorId, isAdmin }: { factorId: string; isAdmin: boolean }) {
  return (
    <div className="flex flex-col gap-4">
      <p>認証アプリに表示されている6桁の数字を入力してください。</p>
      <CodeForm factorId={factorId} isAdmin={isAdmin} />
    </div>
  );
}

/** 6桁の数字を確かめる。確かめたら、管理者は管理の画面へ移る。 */
function CodeForm({ factorId, isAdmin }: { factorId: string; isAdmin: boolean }) {
  const repository = useAuthRepository();
  const navigate = useNavigate();
  const [code, setCode] = useState('');
  const [busy, setBusy] = useState(false);
  const [error, setError] = useState<string | null>(null);
  const [verified, setVerified] = useState(false);

  if (verified) {
    return (
      <StatusMessage title="認証アプリを確かめました">
        <p>管理者の権限が付くと、管理の画面を使えます。</p>
      </StatusMessage>
    );
  }

  const submit = async (event: FormEvent) => {
    event.preventDefault();
    if (busy) return;
    const value = code.replace(/\s/g, '');
    if (!/^\d{6}$/.test(value)) {
      setError('6桁の数字を入力してください。');
      return;
    }
    setBusy(true);
    setError(null);
    try {
      if ((await repository.verifyTotp(factorId, value)) === 'invalidCode') {
        setError('数字が違うか、期限が切れています。新しい数字を入力してください。');
        setBusy(false);
        return;
      }
      if (isAdmin) await navigate('/admin/reports');
      else setVerified(true);
    } catch {
      setError(FAILED);
      setBusy(false);
    }
  };

  return (
    <form
      noValidate
      onSubmit={(event) => {
        void submit(event);
      }}
      className="flex flex-col gap-4"
    >
      <FormField id="totp-code" label="6桁の数字" required error={error ?? undefined}>
        {(props) => (
          <input
            {...props}
            inputMode="numeric"
            autoComplete="one-time-code"
            maxLength={6}
            value={code}
            onChange={(event) => {
              setCode(event.target.value);
            }}
            className={INPUT_CLASS}
          />
        )}
      </FormField>
      <Button type="submit" disabled={busy}>
        {busy ? '確かめています' : '確かめる'}
      </Button>
    </form>
  );
}
