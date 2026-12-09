import { StrictMode } from "react";
import { createRoot } from "react-dom/client";
import App from "./App";
import "./styles.css";

const root = document.getElementById("root");
if (!root) throw new Error("elemento #root em falta");

createRoot(root).render(
  <StrictMode>
    <App />
  </StrictMode>
);
