// Exam page logic. Answers live in the browser (localStorage) first and are
// sent to the API every 10 seconds, so a dropped connection or a restarted
// server never loses an answer.
"use strict";

const $ = (id) => document.getElementById(id);
let attempt = null;      // the attempt returned by the API
let dirty = false;       // answers changed since the last successful save
let timer = null;

async function api(method, path, data) {
  const res = await fetch(path, {
    method,
    headers: data ? { "Content-Type": "application/json" } : {},
    body: data ? JSON.stringify(data) : undefined,
  });
  const json = await res.json().catch(() => ({}));
  if (!res.ok) throw new Error(json.error || `HTTP ${res.status}`);
  return json;
}

function setStatus(text, kind) {
  const el = $("save-status");
  el.textContent = text;
  el.className = "status " + (kind || "");
}

function show(section) {
  for (const id of ["login", "exam", "result"]) $(id).classList.toggle("hidden", id !== section);
}

function localKey() { return `exam-answers-${attempt.attempt_id}`; }

function currentAnswers() {
  const answers = {};
  for (const input of $("questions").querySelectorAll("input:checked")) {
    answers[input.name] = Number(input.value);
  }
  return answers;
}

async function loadInfo() {
  try {
    const info = await api("GET", "/api/info");
    $("served-by").textContent = info.served_by;
    $("version").textContent = info.version;
  } catch { /* footer only */ }
}

async function loadExams() {
  try {
    const exams = await api("GET", "/api/exams");
    $("exams").replaceChildren(...exams.map((exam) => {
      const row = document.createElement("div");
      row.className = "exam-row";
      const text = document.createElement("div");
      text.innerHTML = `<strong></strong><br><small></small>`;
      text.querySelector("strong").textContent = exam.title;
      text.querySelector("small").textContent = `${exam.code} · ${exam.questions} questions · ${exam.duration_minutes} min`;
      const button = document.createElement("button");
      button.textContent = "Start";
      button.addEventListener("click", () => startExam(exam.id));
      row.append(text, button);
      return row;
    }));
  } catch (error) {
    $("exams").innerHTML = `<p class="error"></p>`;
    $("exams").querySelector("p").textContent = `Could not load exams: ${error.message}`;
  }
}

async function startExam(examId) {
  const studentId = $("student").value.trim();
  if (!studentId) { $("student").focus(); return; }
  try {
    attempt = await api("POST", `/api/exams/${examId}/start`, { student_id: studentId });
    if (attempt.submitted) { showResult(attempt); return; }
    const exam = await api("GET", `/api/exams/${examId}`);
    renderExam(exam);
    // Server answers first, then anything newer that only this browser has.
    const local = JSON.parse(localStorage.getItem(localKey()) || "{}");
    restoreAnswers({ ...attempt.answers, ...local });
    show("exam");
    setStatus(attempt.resumed ? "Resumed: your saved answers are back" : "Started", "ok");
    timer = setInterval(autosave, 10000);
  } catch (error) {
    alert(`Could not start the exam: ${error.message}`);
  }
}

function renderExam(exam) {
  $("exam-title").textContent = exam.title;
  const form = $("questions");
  form.replaceChildren(...exam.questions.map((q) => {
    const fieldset = document.createElement("fieldset");
    const legend = document.createElement("legend");
    legend.textContent = `${q.position}. ${q.text}`;
    fieldset.append(legend);
    q.options.forEach((option, index) => {
      const label = document.createElement("label");
      const input = document.createElement("input");
      input.type = "radio";
      input.name = String(q.id);
      input.value = String(index);
      label.append(input, document.createTextNode(option));
      fieldset.append(label);
    });
    return fieldset;
  }));
  form.onchange = () => {
    dirty = true;
    localStorage.setItem(localKey(), JSON.stringify(currentAnswers()));
    setStatus("Unsaved changes…");
  };
}

function restoreAnswers(answers) {
  for (const [questionId, option] of Object.entries(answers)) {
    const input = $("questions").querySelector(`input[name="${questionId}"][value="${option}"]`);
    if (input) input.checked = true;
  }
}

async function autosave() {
  if (!dirty) return;
  const answers = currentAnswers();
  try {
    const saved = await api("PUT", `/api/attempts/${attempt.attempt_id}/answers`, { answers });
    dirty = false;
    setStatus(`Saved ${new Date().toLocaleTimeString()} (${saved.store}, ${saved.served_by})`, "ok");
  } catch (error) {
    setStatus(`Offline, will retry: ${error.message}`, "warn");
  }
}

async function submitExam() {
  if (!confirm("Submit your exam? You cannot change answers after this.")) return;
  $("submit").disabled = true;
  try {
    const result = await api("POST", `/api/attempts/${attempt.attempt_id}/submit`, { answers: currentAnswers() });
    clearInterval(timer);
    localStorage.removeItem(localKey());
    showResult(result);
  } catch (error) {
    alert(`Submit failed, your answers are still saved. Try again. (${error.message})`);
  } finally {
    $("submit").disabled = false;
  }
}

function showResult(result) {
  const total = result.total_questions ?? Object.keys(result.answers).length;
  $("score").textContent = `Score: ${result.score} / ${total}. Submitted at ${new Date(result.submitted_at).toLocaleString()}.`;
  show("result");
}

$("submit").addEventListener("click", submitExam);
$("again").addEventListener("click", () => { attempt = null; show("login"); loadExams(); });
loadInfo();
loadExams();
