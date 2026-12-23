import LoginForm from "./LoginForm";

export const metadata = { title: "Ingresar" };

export default async function LoginPage({ searchParams }) {
  const sp = (await searchParams) || {};
  const next = typeof sp.next === "string" ? sp.next : "/";
  return (
    <div className="login-wrap">
      <div className="login-card">
        <div className="login-logo">
          <img src="/logo.svg" alt="" />
          <h1>Flux<span className="grad-text">Guard</span></h1>
          <p>Monitoreo financiero y operacional</p>
        </div>
        <LoginForm next={next} />
      </div>
    </div>
  );
}
