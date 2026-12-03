import { StrictMode } from 'react';
import { createRoot } from 'react-dom/client';
import { App } from './App';
import './styles.css';
import { purgeLegacyToken } from './lib/auth';

// Earlier versions kept the GitHub OAuth token in this browser; it is not used any more
// (the server keeps it), so delete it before anything renders.
purgeLegacyToken();

const root = document.getElementById('root');
if (!root) throw new Error('#root element not found');

createRoot(root).render(
  <StrictMode>
    <App />
  </StrictMode>,
);
