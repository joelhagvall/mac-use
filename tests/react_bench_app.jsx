import React, { useState, useEffect, useRef } from "react";
import { createRoot } from "react-dom/client";
import { createPortal } from "react-dom";

const INITIAL_ROWS = Array.from({ length: 40 }, (_, i) => ({
  id: i + 1,
  sku: `SKU-${String(1001 + i)}`,
  name: `Widget ${i + 1}`,
  category: i % 3 === 0 ? "compute" : i % 3 === 1 ? "storage" : "network",
  status: i % 4 === 0 ? "active" : "queued",
  price: 19 + i * 3,
}));

function App() {
  const [view, setView] = useState("form");
  const [name, setName] = useState("");
  const [email, setEmail] = useState("");
  const [plan, setPlan] = useState("free");
  const [poNumber, setPoNumber] = useState("");
  const [shipping, setShipping] = useState("standard");
  const [agree, setAgree] = useState(false);
  const [alerts, setAlerts] = useState(false);
  const [notes, setNotes] = useState("");
  const [status, setStatus] = useState("ready");
  const [errorMsg, setErrorMsg] = useState("");
  const [submitCount, setSubmitCount] = useState(0);

  // Table + debounced search + modal portal
  const [rows, setRows] = useState(INITIAL_ROWS);
  const [query, setQuery] = useState("");
  const [searchStatus, setSearchStatus] = useState("all:40");
  const [sortAsc, setSortAsc] = useState(true);
  const [modalRow, setModalRow] = useState(null);
  const [polling, setPolling] = useState(false);
  const [pollTicks, setPollTicks] = useState(0);
  const pollRef = useRef(null);
  const debounceRef = useRef(null);

  // 3-step wizard
  const [wizStep, setWizStep] = useState(1);
  const [wizName, setWizName] = useState("");
  const [wizEmail, setWizEmail] = useState("");
  const [wizTier, setWizTier] = useState("starter");
  const [wizNotes, setWizNotes] = useState("");
  const [wizAgree, setWizAgree] = useState(false);
  const [wizReceipt, setWizReceipt] = useState("");
  const [wizError, setWizError] = useState("");

  useEffect(() => {
    if (!polling) {
      if (pollRef.current) clearTimeout(pollRef.current);
      return;
    }
    let alive = true;
    const tick = () => {
      if (!alive) return;
      setPollTicks((c) => c + 1);
      pollRef.current = setTimeout(tick, 45);
    };
    pollRef.current = setTimeout(tick, 45);
    return () => {
      alive = false;
      if (pollRef.current) clearTimeout(pollRef.current);
    };
  }, [polling]);

  const handleSyncApply = () => {
    if (!name.trim() || !email.includes("@")) {
      setErrorMsg("invalid-input");
      setStatus("error:invalid-input");
      return;
    }
    setErrorMsg("");
    setSubmitCount((c) => c + 1);
    setStatus(`sync:${name.trim()}:${plan}:${shipping}:${agree ? "yes" : "no"}`);
  };

  const handleAsyncApply = async () => {
    if (!name.trim() || !email.includes("@") || !agree) {
      setErrorMsg("validation-failed");
      setStatus("error:validation-failed");
      return;
    }
    setErrorMsg("");
    setStatus("submitting...");
    try {
      const res = await fetch("/api/orders", {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({
          name: name.trim(),
          email: email.trim(),
          plan,
          poNumber,
          shipping,
          agree,
          alerts,
          notes,
        }),
      });
      const reader = res.body.getReader();
      const dec = new TextDecoder();
      let raw = "";
      for (;;) {
        const chunk = await reader.read();
        if (chunk.done) break;
        raw += dec.decode(chunk.value, { stream: true });
      }
      raw += dec.decode();
      const data = JSON.parse(raw);
      setSubmitCount((c) => c + 1);
      setStatus(`submitted:${data.orderId}:${data.name}:${data.plan}:${data.shipping}`);
      setRows((prev) => [
        {
          id: prev.length + 1,
          sku: data.orderId,
          name: data.name,
          category: data.plan,
          status: "confirmed",
          price: data.total,
        },
        ...prev.slice(0, 39),
      ]);
    } catch (err) {
      setStatus("error:network");
    }
  };

  const handleSearchChange = (e) => {
    const val = e.target.value;
    setQuery(val);
    if (debounceRef.current) clearTimeout(debounceRef.current);
    debounceRef.current = setTimeout(async () => {
      try {
        const res = await fetch(`/api/search?q=${encodeURIComponent(val)}`);
        const data = await res.json();
        setRows(data.rows);
        setSearchStatus(`found:${data.rows.length}:${val}`);
      } catch (err) {
        setSearchStatus("search-error");
      }
    }, 35);
  };

  const handleSortToggle = () => {
    setSortAsc((prev) => {
      const next = !prev;
      setRows((cur) => [...cur].sort((a, b) => (next ? a.price - b.price : b.price - a.price)));
      return next;
    });
  };

  const handleConfirmModal = async () => {
    if (!modalRow) return;
    const targetId = modalRow.id;
    const res = await fetch(`/api/approve?id=${targetId}`);
    const data = await res.json();
    setRows((cur) => cur.map((r) => (r.id === targetId ? { ...r, status: data.status } : r)));
    setStatus(`approved:${targetId}:${data.status}`);
    setModalRow(null);
  };

  const handleWizStep1Next = async () => {
    if (!wizName.trim() || !wizEmail.includes("@")) {
      setWizError("step1-invalid");
      return;
    }
    setWizError("");
    const res = await fetch(`/api/check-email?email=${encodeURIComponent(wizEmail.trim())}`);
    const data = await res.json();
    if (!data.available) {
      setWizError("email-taken");
      return;
    }
    setWizStep(2);
  };

  const handleWizStep2Next = () => {
    setWizError("");
    setWizStep(3);
  };

  const handleWizFinish = async () => {
    if (!wizAgree) {
      setWizError("must-agree");
      return;
    }
    setWizError("");
    const res = await fetch("/api/wizard", {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({ name: wizName, email: wizEmail, tier: wizTier, notes: wizNotes }),
    });
    const data = await res.json();
    setWizReceipt(`wiz:${data.code}:${data.name}:${data.tier}`);
    setStatus(`wiz-done:${data.code}:${data.tier}`);
  };

  const resetAll = () => {
    setName("");
    setEmail("");
    setPlan("free");
    setPoNumber("");
    setShipping("standard");
    setAgree(false);
    setAlerts(false);
    setNotes("");
    setStatus("ready");
    setErrorMsg("");
    setRows(INITIAL_ROWS);
    setQuery("");
    setSearchStatus("all:40");
    setModalRow(null);
    setWizStep(1);
    setWizName("");
    setWizEmail("");
    setWizTier("starter");
    setWizNotes("");
    setWizAgree(false);
    setWizReceipt("");
    setWizError("");
  };

  return (
    <main id="app-root">
      <header>
        <h1>React 19 Order Console</h1>
        <nav aria-label="Views">
          <button type="button" id="nav-form" onClick={() => setView("form")}>Order Form</button>
          <button type="button" id="nav-table" onClick={() => setView("table")}>Inventory Table</button>
          <button type="button" id="nav-wizard" onClick={() => setView("wizard")}>Setup Wizard</button>
          <button type="button" id="toggle-poll" onClick={() => setPolling((p) => !p)}>
            {polling ? "Stop Poll" : "Start Poll"}
          </button>
          <button type="button" id="reset-app" onClick={resetAll}>Reset</button>
        </nav>
        <p id="status-banner" role="status">{status}</p>
        {errorMsg ? <p id="error-banner" role="alert">{errorMsg}</p> : null}
        <span id="meta-counts" data-submits={submitCount} data-polls={pollTicks}>
          submits:{submitCount}
        </span>
      </header>

      {view === "form" && (
        <section id="form-view" aria-label="Order Form">
          <form onSubmit={(e) => e.preventDefault()}>
            <div>
              <label htmlFor="customer-name">Customer Name</label>
              <input id="customer-name" name="customerName" value={name} onChange={(e) => setName(e.target.value)} placeholder="Full name" required />
            </div>
            <div>
              <label htmlFor="customer-email">Customer Email</label>
              <input id="customer-email" name="customerEmail" type="email" value={email} onChange={(e) => setEmail(e.target.value)} placeholder="name@example.com" required />
            </div>
            <div>
              <label htmlFor="plan-select">Plan</label>
              <select id="plan-select" name="plan" value={plan} onChange={(e) => setPlan(e.target.value)}>
                <option value="free">Free</option>
                <option value="pro">Pro</option>
                <option value="enterprise">Enterprise</option>
              </select>
            </div>
            {plan === "enterprise" && (
              <div>
                <label htmlFor="po-number">PO Number</label>
                <input id="po-number" name="poNumber" value={poNumber} onChange={(e) => setPoNumber(e.target.value)} placeholder="PO-12345" />
              </div>
            )}
            <fieldset>
              <legend>Shipping</legend>
              <label>
                <input id="ship-standard" type="radio" name="shipping" value="standard" checked={shipping === "standard"} onChange={() => setShipping("standard")} /> Standard
              </label>
              <label>
                <input id="ship-express" type="radio" name="shipping" value="express" checked={shipping === "express"} onChange={() => setShipping("express")} /> Express
              </label>
            </fieldset>
            <div>
              <label>
                <input id="agree-terms" name="agreeTerms" type="checkbox" checked={agree} onChange={(e) => setAgree(e.target.checked)} /> Agree to terms
              </label>
            </div>
            <div>
              <button
                type="button"
                id="notify-switch"
                role="switch"
                aria-checked={alerts ? "true" : "false"}
                onClick={() => {
                  setAlerts((a) => {
                    const next = !a;
                    setStatus(`alerts:${next ? "on" : "off"}`);
                    return next;
                  });
                }}
              >
                Live Alerts
              </button>
            </div>
            <div>
              <label htmlFor="order-notes">Order Notes</label>
              <textarea id="order-notes" name="orderNotes" value={notes} onChange={(e) => setNotes(e.target.value)} placeholder="Delivery notes" />
            </div>
            <div>
              <button type="button" id="apply-sync" onClick={handleSyncApply}>Apply Sync</button>
              <button type="button" id="apply-async" onClick={handleAsyncApply}>Apply Async</button>
            </div>
          </form>
          <section id="compact-table">
            <h2>Recent Items</h2>
            <table>
              <thead><tr><th>SKU</th><th>Name</th><th>Status</th><th>Action</th></tr></thead>
              <tbody>
                {rows.slice(0, 25).map((r) => (
                  <tr key={r.id}>
                    <td>{r.sku}</td>
                    <td>{r.name}</td>
                    <td id={`row-st-${r.id}`}>{r.status}</td>
                    <td>
                      <button type="button" id={`approve-${r.id}`} onClick={() => setModalRow(r)}>Review {r.sku}</button>
                    </td>
                  </tr>
                ))}
              </tbody>
            </table>
          </section>
        </section>
      )}

      {view === "table" && (
        <section id="table-view" aria-label="Inventory Table">
          <div>
            <label htmlFor="table-search">Search Inventory</label>
            <input id="table-search" name="tableSearch" value={query} onChange={handleSearchChange} placeholder="Filter by name or category" />
            <button type="button" id="sort-price" onClick={handleSortToggle}>
              Sort Price ({sortAsc ? "Asc" : "Desc"})
            </button>
            <span id="search-status">{searchStatus}</span>
          </div>
          <table>
            <thead><tr><th>SKU</th><th>Name</th><th>Category</th><th>Price</th><th>Status</th><th>Action</th></tr></thead>
            <tbody>
              {rows.map((r) => (
                <tr key={r.id}>
                  <td>{r.sku}</td>
                  <td>{r.name}</td>
                  <td>{r.category}</td>
                  <td>${r.price}</td>
                  <td>{r.status}</td>
                  <td>
                    <button type="button" id={`tbl-review-${r.id}`} onClick={() => setModalRow(r)}>Review {r.sku}</button>
                  </td>
                </tr>
              ))}
            </tbody>
          </table>
        </section>
      )}

      {view === "wizard" && (
        <section id="wizard-view" aria-label="Setup Wizard">
          <h2 id="wiz-heading">Step {wizStep} of 3</h2>
          {wizError ? <p id="wiz-error" role="alert">{wizError}</p> : null}
          {wizStep === 1 && (
            <div>
              <label htmlFor="wiz-name">Account Name</label>
              <input id="wiz-name" name="wizName" value={wizName} onChange={(e) => setWizName(e.target.value)} />
              <label htmlFor="wiz-email">Work Email</label>
              <input id="wiz-email" name="wizEmail" type="email" value={wizEmail} onChange={(e) => setWizEmail(e.target.value)} />
              <button type="button" id="wiz-next-1" onClick={handleWizStep1Next}>Next Step</button>
            </div>
          )}
          {wizStep === 2 && (
            <div>
              <label htmlFor="wiz-tier">Workspace Tier</label>
              <select id="wiz-tier" name="wizTier" value={wizTier} onChange={(e) => setWizTier(e.target.value)}>
                <option value="starter">Starter</option>
                <option value="growth">Growth</option>
                <option value="scale">Scale</option>
              </select>
              <label htmlFor="wiz-notes">Team Notes</label>
              <textarea id="wiz-notes" name="wizNotes" value={wizNotes} onChange={(e) => setWizNotes(e.target.value)} />
              <button type="button" id="wiz-next-2" onClick={handleWizStep2Next}>Continue Review</button>
            </div>
          )}
          {wizStep === 3 && (
            <div>
              <p id="wiz-summary">Summary: {wizName} / {wizEmail} / {wizTier}</p>
              <label>
                <input id="wiz-agree" name="wizAgree" type="checkbox" checked={wizAgree} onChange={(e) => setWizAgree(e.target.checked)} /> Accept Terms
              </label>
              <button type="button" id="wiz-finish" onClick={handleWizFinish}>Complete Setup</button>
              {wizReceipt ? <p id="wiz-receipt">{wizReceipt}</p> : null}
            </div>
          )}
        </section>
      )}

      {modalRow &&
        createPortal(
          <div id="review-modal" role="dialog" aria-modal="true" aria-label={`Review ${modalRow.sku}`}>
            <h3>Confirm Approval for {modalRow.sku}</h3>
            <p>Approve item {modalRow.name} (${modalRow.price})?</p>
            <button type="button" id="modal-confirm" onClick={handleConfirmModal}>Confirm Approval</button>
            <button type="button" id="modal-cancel" onClick={() => setModalRow(null)}>Cancel</button>
          </div>,
          document.body
        )}
    </main>
  );
}

createRoot(document.getElementById("root")).render(<App />);
