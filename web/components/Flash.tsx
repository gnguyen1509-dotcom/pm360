export default function Flash({ sp }: { sp: Record<string, string | string[] | undefined> }) {
  const ok = typeof sp.ok === 'string' ? sp.ok : null;
  const loi = typeof sp.loi === 'string' ? sp.loi : null;
  return (
    <>
      {ok && <div className="alert ok" role="status">✓ {ok}</div>}
      {loi && <div className="alert loi" role="alert">✗ {loi}</div>}
    </>
  );
}
