"use client";
// Marco del portal: menú lateral (grupos desplegables, enlace activo resaltado) y barra superior.
import Link from "next/link";
import { usePathname } from "next/navigation";
import { useEffect, useState } from "react";
import Icon from "./Icon";

export default function Shell({ nav, user, tenantName, roleName, logoutAction, viewing, exitAction, children }) {
  const path = usePathname();
  const [open, setOpen] = useState(false);
  useEffect(() => setOpen(false), [path]);
  const isActive = (href) => (href === "/" ? path === "/" : path === href || path.startsWith(href + "/"));
  const initials = (user.name || "U").split(/\s+/).map((p) => p[0]).slice(0, 2).join("").toUpperCase();

  return (
    <div className={`shell${open ? " nav-open" : ""}`}>
      <aside className="sidebar" aria-label="Menú principal">
        <Link href="/" className="sb-brand">
          <img src="/logo.svg" alt="" />
          <span><b>FluxGuard</b><small>Monitoreo financiero</small></span>
        </Link>
        <nav className="sb-nav">
          <Link href="/" className={`sb-link${isActive("/") ? " active" : ""}`}><Icon name="home" className="sb-ico" /> Inicio</Link>
          {nav.map((g) => {
            const has = g.items.some((i) => isActive(i.href));
            if (g.items.length === 1) {
              const i = g.items[0];
              return <Link key={g.id} href={i.href} className={`sb-link${has ? " active" : ""}`}><Icon name={g.icon} className="sb-ico" /> {g.title}</Link>;
            }
            return (
              <details key={g.id} className={`sb-group${has ? " has-active" : ""}`} open={has || undefined}>
                <summary><Icon name={g.icon} className="sb-ico" /> {g.title} <Icon name="chev" size={16} className="chev" /></summary>
                <div className="sb-sub">
                  {g.items.map((i) => <Link key={i.href} href={i.href} className={isActive(i.href) ? "active" : ""}>{i.label}</Link>)}
                </div>
              </details>
            );
          })}
        </nav>
        <div className="sb-foot">FluxGuard por Fluxa</div>
      </aside>
      <div className="main">
        <header className="topbar">
          <button className="menu-btn" type="button" aria-label="Abrir menú" onClick={() => setOpen((v) => !v)}><Icon name="menu" size={18} /></button>
          <div className="tenant">{tenantName}<small>{roleName}</small></div>
          <div className="spacer" />
          <div className="user-chip">
            <div className="avatar" aria-hidden="true">{initials}</div>
            <div className="who">{user.name}<small>@{user.username}</small></div>
            <Link className="top-btn" href="/cuenta">Mi cuenta</Link>
            <form action={logoutAction}><button className="top-btn" type="submit" title="Cerrar sesión"><Icon name="out" size={15} /></button></form>
          </div>
        </header>
        {viewing ? (
          <div className="viewing-bar" role="status">
            <span>Estás dentro de <b>{viewing}</b> como Plataforma. Lo que hagas aquí queda registrado con tu usuario.</span>
            <form action={exitAction}><button className="btn btn-sm" type="submit">Volver a Plataforma</button></form>
          </div>
        ) : null}
        <main className="content">{children}</main>
      </div>
    </div>
  );
}
