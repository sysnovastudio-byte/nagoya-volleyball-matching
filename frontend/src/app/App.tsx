import { createRoutesFromElements, Route } from 'react-router';
import { ActivityPage } from '../features/applications/ActivityPage';
import { ApplicantsPage } from '../features/applications/ApplicantsPage';
import {
  ConfirmEmailPage,
  ResendVerificationPage,
  VerificationSentPage,
} from '../features/auth/EmailVerificationPages';
import { LoginPage } from '../features/auth/LoginPage';
import { RequireLogin } from '../features/auth/RequireLogin';
import { RequireProfile } from '../features/auth/RequireProfile';
import { SessionProvider } from '../features/auth/SessionProvider';
import { SignUpPage } from '../features/auth/SignUpPage';
import { CreateEventPage } from '../features/events/CreateEventPage';
import { EventDetailPage } from '../features/events/EventDetailPage';
import { EventListPage } from '../features/events/EventListPage';
import { ProfileEditPage } from '../features/profiles/ProfileEditPage';
import { ReportPage } from '../features/reports/ReportPage';
import { MyProfilePage, UserProfilePage } from '../features/profiles/ProfilePages';
import { SettingsPage } from '../features/settings/SettingsPage';
import { ConversationsPage } from '../features/conversations/ConversationsPage';
import { NotificationsPage } from '../features/notifications/NotificationsPage';
import { AppLayout } from './AppLayout';
import { LazyLoadError } from './LazyLoadError';
import { NotFoundPage } from './NotFoundPage';

/** すべての画面の外側。ログイン状態を、どの画面からも読めるようにする。 */
function RootLayout() {
  return (
    <SessionProvider>
      <AppLayout />
    </SessionProvider>
  );
}

/**
 * 開く回数の少ない画面（パスワード再設定・規約・退会・管理）は、開くときに読み込む
 * （docs/13の4-3、09の決定記録 2026-11-27）。最初に読み込むJSを小さくするため。
 */
const lazyPasswordReset = () => import('../features/auth/PasswordResetPages');
const lazyLegal = () => import('../features/legal/LegalPages');
const lazyReportAdmin = () => import('../features/admin/ReportAdminPages');
const lazyUserAdmin = () => import('../features/admin/UserAdminPages');

/**
 * 画面の経路。createBrowserRouter（本番）と createMemoryRouter（テスト）で同じものを使う。
 * 入力中の移動を確認する useBlocker を使うため、データルーターにしている。
 */
export const appRoutes = createRoutesFromElements(
  <Route element={<RootLayout />}>
    <Route index element={<EventListPage />} />
    <Route path="events/:eventId" element={<EventDetailPage />} />
    <Route path="login" element={<LoginPage />} />
    <Route path="signup" element={<SignUpPage />} />
    <Route path="signup/sent" element={<VerificationSentPage />} />
    <Route path="auth/confirm" element={<ConfirmEmailPage />} />
    <Route path="auth/resend" element={<ResendVerificationPage />} />
    {/* パスワード再設定（SCR-004）。ログイン中はパスワードの変更として使う（Q-50） */}
    {/* 開くときに読み込む画面。読み込めなければ LazyLoadError を示す（2026-11-30 ユーザーの決定）。
        エラーの表示は、読み込む経路そのものではなく外側に置かないと示されない */}
    <Route errorElement={<LazyLoadError />}>
      <Route
        path="password-reset"
        lazy={async () => ({ Component: (await lazyPasswordReset()).PasswordResetRequestPage })}
      />
      <Route
        path="password-reset/confirm"
        lazy={async () => ({ Component: (await lazyPasswordReset()).PasswordResetConfirmPage })}
      />
      <Route path="terms" lazy={async () => ({ Component: (await lazyLegal()).TermsPage })} />
      <Route
        path="privacy"
        lazy={async () => ({ Component: (await lazyLegal()).PrivacyPolicyPage })}
      />
    </Route>

    {/* 要ログインの画面。仮の画面は、作るときに置き換える */}
    <Route element={<RequireLogin />}>
      {/* 必須プロフィールが必要な画面。未登録なら SCR-014 へ移る（docs/11の3-4） */}
      <Route element={<RequireProfile />}>
        <Route path="events/new" element={<CreateEventPage />} />
        <Route path="conversations" element={<ConversationsPage />} />
        <Route path="conversations/:conversationId" element={<ConversationsPage />} />
      </Route>
      <Route path="events/:eventId/applicants" element={<ApplicantsPage />} />
      <Route path="activity" element={<ActivityPage />} />
      <Route path="notifications" element={<NotificationsPage />} />
      <Route path="profile" element={<MyProfilePage />} />
      <Route path="profile/edit" element={<ProfileEditPage />} />
      <Route path="users/:userId" element={<UserProfilePage />} />
      {/* 通報（SCR-019）。管理者・利用停止中の人は RequireLogin が案内を示す */}
      <Route path="report/:kind/:targetId" element={<ReportPage />} />
    </Route>
    {/* 要ログイン。ログアウト・退会の後の表示が違うため、画面の中で確認する */}
    <Route path="settings" element={<SettingsPage />} />
    <Route errorElement={<LazyLoadError />}>
      <Route
        path="settings/withdraw"
        lazy={async () => ({
          Component: (await import('../features/account/WithdrawalPage')).WithdrawalPage,
        })}
      />
      {/* 認証アプリの登録と確認（docs/11の4-1）。管理者と、管理者にするプロフィールのないアカウントだけ */}
      <Route
        path="settings/mfa"
        lazy={async () => ({
          Component: (await import('../features/admin/MfaPage')).MfaPage,
        })}
      />
      {/* 管理の画面（SCR-021・022）。入口は設定だけ（docs/11の4-1）。権限は窓口が確かめる */}
      <Route
        path="admin"
        lazy={async () => ({
          Component: (await import('../features/admin/AdminParts')).RequireAdmin,
        })}
      >
        <Route
          path="reports"
          lazy={async () => ({ Component: (await lazyReportAdmin()).ReportListPage })}
        />
        <Route
          path="reports/:reportId"
          lazy={async () => ({ Component: (await lazyReportAdmin()).ReportDetailPage })}
        />
        <Route
          path="users"
          lazy={async () => ({ Component: (await lazyUserAdmin()).UserSearchPage })}
        />
        <Route
          path="users/:userId"
          lazy={async () => ({ Component: (await lazyUserAdmin()).UserDetailPage })}
        />
      </Route>
    </Route>

    <Route path="*" element={<NotFoundPage />} />
  </Route>,
);
