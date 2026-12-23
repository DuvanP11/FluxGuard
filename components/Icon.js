// Íconos de línea propios (sin librerías externas). Heredan el color del texto.
const P = {
  home: <path d="M3.5 11 12 3.5 20.5 11v8.5a1.5 1.5 0 0 1-1.5 1.5H5a1.5 1.5 0 0 1-1.5-1.5zM9.5 21v-5.5a2.5 2.5 0 0 1 5 0V21" />,
  trans: <path d="M4 8h14l-3.5-3.5M20 16H6l3.5 3.5" />,
  oper: <path d="M3 12h4l3-7 4 14 3-7h4" />,
  inf: <><rect x="4.5" y="3" width="15" height="18" rx="2.2" /><path d="M8.5 8h7M8.5 12h7M8.5 16h4.5" /></>,
  admin: <><circle cx="12" cy="8" r="3.5" /><path d="M5 20a7 7 0 0 1 14 0" /></>,
  plat: <><rect x="3.5" y="4" width="17" height="6" rx="1.8" /><rect x="3.5" y="14" width="17" height="6" rx="1.8" /><path d="M7 7h.01M7 17h.01" /></>,
  chev: <path d="m9 6 6 6-6 6" />,
  out: <path d="M15 4h3a2 2 0 0 1 2 2v12a2 2 0 0 1-2 2h-3M10 16l4-4-4-4M14 12H4" />,
  down: <path d="M12 4v11m0 0-4.5-4.5M12 15l4.5-4.5M5 20h14" />,
  shield: <path d="M12 3 4.5 6v5.5c0 4.6 3.1 8.2 7.5 9.5 4.4-1.3 7.5-4.9 7.5-9.5V6z" />,
  menu: <path d="M4 7h16M4 12h16M4 17h16" />,
  upload: <path d="M12 20V9m0 0-4.5 4.5M12 9l4.5 4.5M5 4h14" />,
  lock: <><rect x="5" y="10.5" width="14" height="10" rx="2" /><path d="M8 10.5V7.5a4 4 0 0 1 8 0v3" /></>,
};

export default function Icon({ name, size = 20, className = "", title }) {
  return (
    <svg className={className} width={size} height={size} viewBox="0 0 24 24" fill="none" stroke="currentColor"
      strokeWidth="1.8" strokeLinecap="round" strokeLinejoin="round" aria-hidden={title ? undefined : true} role={title ? "img" : undefined}>
      {title ? <title>{title}</title> : null}
      {P[name] ?? null}
    </svg>
  );
}
