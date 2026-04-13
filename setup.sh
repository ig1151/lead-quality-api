#!/bin/bash
set -e

echo "🚀 Building Lead Quality API..."

cat > src/types/index.ts << 'HEREDOC'
export type LeadQuality = 'excellent' | 'good' | 'fair' | 'poor';
export type CompanySize = 'solo' | 'small' | 'medium' | 'large' | 'enterprise' | 'unknown';

export interface ScoreRequest {
  email?: string;
  phone?: string;
  domain?: string;
  company_name?: string;
  ip?: string;
}

export interface ContactData {
  email_valid: boolean;
  email_disposable: boolean;
  email_free_provider: boolean;
  email_role_based: boolean;
  phone_valid: boolean;
  phone_line_type: string;
}

export interface CompanyData {
  name?: string;
  domain?: string;
  description?: string;
  industry?: string;
  company_size?: CompanySize;
  is_b2b?: boolean;
  has_website?: boolean;
  technologies?: string[];
}

export interface ConversionSignals {
  likely_to_convert: boolean;
  confidence: number;
  positive_signals: string[];
  negative_signals: string[];
}

export interface LeadScoreResponse {
  id: string;
  lead_score: number;
  quality: LeadQuality;
  is_b2b: boolean;
  likely_to_convert: boolean;
  conversion_confidence: number;
  contact: ContactData;
  company?: CompanyData;
  conversion_signals: ConversionSignals;
  checks_performed: string[];
  latency_ms: number;
  created_at: string;
}

export interface BatchRequest {
  leads: ScoreRequest[];
}

export interface BatchResponse {
  batch_id: string;
  total: number;
  results: LeadScoreResponse[];
  latency_ms: number;
}
HEREDOC

cat > src/utils/config.ts << 'HEREDOC'
import 'dotenv/config';
function required(key: string): string { const val = process.env[key]; if (!val) throw new Error(`Missing required env var: ${key}`); return val; }
function optional(key: string, fallback: string): string { return process.env[key] ?? fallback; }
export const config = {
  anthropic: { apiKey: required('ANTHROPIC_API_KEY'), model: optional('ANTHROPIC_MODEL', 'claude-sonnet-4-20250514') },
  server: { port: parseInt(optional('PORT', '3000'), 10), nodeEnv: optional('NODE_ENV', 'development'), apiVersion: optional('API_VERSION', 'v1') },
  rateLimit: { windowMs: parseInt(optional('RATE_LIMIT_WINDOW_MS', '60000'), 10), maxFree: parseInt(optional('RATE_LIMIT_MAX_FREE', '20'), 10), maxPro: parseInt(optional('RATE_LIMIT_MAX_PRO', '500'), 10) },
  logging: { level: optional('LOG_LEVEL', 'info') },
} as const;
HEREDOC

cat > src/utils/logger.ts << 'HEREDOC'
import pino from 'pino';
import { config } from './config';
export const logger = pino({
  level: config.logging.level,
  transport: config.server.nodeEnv === 'development' ? { target: 'pino-pretty', options: { colorize: true } } : undefined,
  base: { service: 'lead-quality-api' },
  timestamp: pino.stdTimeFunctions.isoTime,
  redact: { paths: ['req.headers.authorization'], censor: '[REDACTED]' },
});
HEREDOC

cat > src/utils/validation.ts << 'HEREDOC'
import Joi from 'joi';
export const scoreSchema = Joi.object({
  email: Joi.string().optional(),
  phone: Joi.string().optional(),
  domain: Joi.string().optional(),
  company_name: Joi.string().optional(),
  ip: Joi.string().optional(),
}).or('email', 'domain', 'company_name').messages({
  'object.missing': 'At least one of email, domain, or company_name is required',
});
export const batchSchema = Joi.object({
  leads: Joi.array().items(scoreSchema).min(1).max(20).required().messages({ 'array.max': 'Batch endpoint accepts a maximum of 20 leads per request' }),
});
HEREDOC

cat > src/utils/email.utils.ts << 'HEREDOC'
import { promises as dnsPromises } from 'dns';

const DISPOSABLE = new Set(['mailinator.com','guerrillamail.com','tempmail.com','throwaway.email','yopmail.com','trashmail.com','maildrop.cc','10minutemail.com','tempinbox.com','fakeinbox.com','discard.email','spam4.me']);
const FREE = new Set(['gmail.com','yahoo.com','hotmail.com','outlook.com','aol.com','icloud.com','protonmail.com','mail.com','zoho.com','gmx.com','live.com','me.com','googlemail.com']);
const ROLE = new Set(['admin','info','support','help','contact','sales','billing','noreply','no-reply','webmaster','postmaster','abuse','security','marketing','newsletter']);

export async function analyzeEmail(email: string) {
  const emailRegex = /^[^\s@]+@[^\s@]+\.[^\s@]+$/;
  const formatValid = emailRegex.test(email);
  const [username, domain] = email.split('@');
  let mxFound = false;
  if (formatValid && domain) {
    try { const mx = await dnsPromises.resolveMx(domain); mxFound = mx.length > 0; } catch { mxFound = false; }
  }
  return {
    valid: formatValid && mxFound,
    disposable: DISPOSABLE.has(domain?.toLowerCase() ?? ''),
    free_provider: FREE.has(domain?.toLowerCase() ?? ''),
    role_based: ROLE.has((username ?? '').toLowerCase().split('+')[0]),
    domain: domain ?? '',
    is_business: !FREE.has(domain?.toLowerCase() ?? '') && !DISPOSABLE.has(domain?.toLowerCase() ?? '') && mxFound,
  };
}
HEREDOC

cat > src/utils/phone.utils.ts << 'HEREDOC'
import { parsePhoneNumberFromString } from 'libphonenumber-js';

export function analyzePhone(phone: string, countryCode?: string) {
  try {
    const parsed = parsePhoneNumberFromString(phone, countryCode as never);
    if (!parsed) return { valid: false, line_type: 'unknown', is_voip: false };
    const type = parsed.getType();
    const lineType = type === 'MOBILE' ? 'mobile' : type === 'FIXED_LINE' ? 'landline' : type === 'VOIP' ? 'voip' : type === 'TOLL_FREE' ? 'toll_free' : type === 'FIXED_LINE_OR_MOBILE' ? 'mobile' : 'unknown';
    return { valid: parsed.isValid(), line_type: lineType, is_voip: lineType === 'voip' };
  } catch { return { valid: false, line_type: 'unknown', is_voip: false }; }
}
HEREDOC

cat > src/utils/scraper.ts << 'HEREDOC'
import axios from 'axios';
import * as cheerio from 'cheerio';
import { logger } from './logger';

export async function scrapeWebsite(domain: string): Promise<string> {
  const url = domain.startsWith('http') ? domain : `https://${domain}`;
  try {
    const response = await axios.get(url, { timeout: 8000, headers: { 'User-Agent': 'Mozilla/5.0 (compatible; LeadQualityBot/1.0)' }, maxRedirects: 3 });
    const $ = cheerio.load(response.data as string);
    $('script, style, nav, footer, header').remove();
    const title = $('title').text().trim();
    const metaDesc = $('meta[name="description"]').attr('content') ?? '';
    const h1 = $('h1').first().text().trim();
    const bodyText = $('body').text().replace(/\s+/g, ' ').trim().slice(0, 2000);
    return `Title: ${title}\nDescription: ${metaDesc}\nH1: ${h1}\nBody: ${bodyText}`;
  } catch (err) {
    logger.warn({ domain, err }, 'Failed to scrape website');
    return `Domain: ${domain}`;
  }
}
HEREDOC

cat > src/services/leadquality.service.ts << 'HEREDOC'
import Anthropic from '@anthropic-ai/sdk';
import { v4 as uuidv4 } from 'uuid';
import { config } from '../utils/config';
import { logger } from '../utils/logger';
import { analyzeEmail } from '../utils/email.utils';
import { analyzePhone } from '../utils/phone.utils';
import { scrapeWebsite } from '../utils/scraper';
import type { ScoreRequest, LeadScoreResponse, LeadQuality, CompanySize } from '../types/index';

const client = new Anthropic({ apiKey: config.anthropic.apiKey });

function getQuality(score: number): LeadQuality {
  if (score >= 80) return 'excellent';
  if (score >= 60) return 'good';
  if (score >= 40) return 'fair';
  return 'poor';
}

export async function scoreLead(req: ScoreRequest): Promise<LeadScoreResponse> {
  const id = `lead_${uuidv4().replace(/-/g, '').slice(0, 12)}`;
  const t0 = Date.now();
  const checksPerformed: string[] = [];

  logger.info({ id, email: req.email, domain: req.domain }, 'Starting lead scoring');

  let emailData = { valid: false, disposable: false, free_provider: false, role_based: false, domain: '', is_business: false };
  let phoneData = { valid: false, line_type: 'unknown', is_voip: false };
  let websiteContent = '';
  let companyDomain = req.domain ?? '';

  if (req.email) {
    checksPerformed.push('email');
    emailData = await analyzeEmail(req.email);
    if (!companyDomain && emailData.domain && !emailData.free_provider) {
      companyDomain = emailData.domain;
    }
  }

  if (req.phone) {
    checksPerformed.push('phone');
    phoneData = analyzePhone(req.phone);
  }

  if (companyDomain) {
    checksPerformed.push('domain');
    websiteContent = await scrapeWebsite(companyDomain);
  }

  const isB2b = emailData.is_business || (!emailData.free_provider && emailData.valid);

  let companyData = undefined;
  let positiveSignals: string[] = [];
  let negativeSignals: string[] = [];
  let conversionScore = 50;

  if (companyDomain || req.company_name) {
    checksPerformed.push('company');
    try {
      const prompt = `Analyze this company and score lead quality for B2B sales.
Company: ${req.company_name ?? companyDomain}
Website content: ${websiteContent}

Return ONLY valid JSON:
{
  "name": "<company name>",
  "domain": "${companyDomain}",
  "description": "<1-2 sentence description>",
  "industry": "<industry>",
  "company_size": "<solo|small|medium|large|enterprise>",
  "is_b2b": <boolean>,
  "has_website": <boolean>,
  "technologies": ["<tech1>", "<tech2>"],
  "positive_signals": ["<signal1>", "<signal2>"],
  "negative_signals": ["<signal1>"],
  "conversion_score": <integer 0-100>
}`;

      const response = await client.messages.create({
        model: config.anthropic.model,
        max_tokens: 512,
        messages: [{ role: 'user', content: prompt }],
      });

      const raw = response.content.find(b => b.type === 'text')?.text ?? '{}';
      const parsed = JSON.parse(raw.replace(/```json|```/g, '').trim());

      companyData = {
        name: parsed.name,
        domain: companyDomain,
        description: parsed.description,
        industry: parsed.industry,
        company_size: (parsed.company_size ?? 'unknown') as CompanySize,
        is_b2b: parsed.is_b2b ?? isB2b,
        has_website: parsed.has_website ?? !!companyDomain,
        technologies: parsed.technologies ?? [],
      };

      positiveSignals = parsed.positive_signals ?? [];
      negativeSignals = parsed.negative_signals ?? [];
      conversionScore = parsed.conversion_score ?? 50;

    } catch (err) {
      logger.warn({ id, err }, 'Company enrichment failed — using defaults');
    }
  }

  if (emailData.valid && !emailData.disposable && !emailData.free_provider) { positiveSignals.push('Business email address'); conversionScore += 10; }
  if (emailData.disposable) { negativeSignals.push('Disposable email detected'); conversionScore -= 30; }
  if (emailData.free_provider) { negativeSignals.push('Free email provider (not business)'); conversionScore -= 10; }
  if (emailData.role_based) { negativeSignals.push('Role-based email address'); conversionScore -= 5; }
  if (phoneData.valid && !phoneData.is_voip) { positiveSignals.push('Valid direct phone number'); conversionScore += 10; }
  if (phoneData.is_voip) { negativeSignals.push('VoIP phone number'); conversionScore -= 10; }
  if (!phoneData.valid && req.phone) { negativeSignals.push('Invalid phone number'); conversionScore -= 15; }

  const leadScore = Math.min(100, Math.max(0, conversionScore));
  const quality = getQuality(leadScore);
  const likelyToConvert = leadScore >= 60;
  const confidence = Math.min(1, Math.max(0, leadScore / 100));

  logger.info({ id, leadScore, quality, likelyToConvert }, 'Lead scoring complete');

  return {
    id,
    lead_score: leadScore,
    quality,
    is_b2b: companyData?.is_b2b ?? isB2b,
    likely_to_convert: likelyToConvert,
    conversion_confidence: parseFloat(confidence.toFixed(2)),
    contact: {
      email_valid: emailData.valid,
      email_disposable: emailData.disposable,
      email_free_provider: emailData.free_provider,
      email_role_based: emailData.role_based,
      phone_valid: phoneData.valid,
      phone_line_type: phoneData.line_type,
    },
    ...(companyData && { company: companyData }),
    conversion_signals: {
      likely_to_convert: likelyToConvert,
      confidence: parseFloat(confidence.toFixed(2)),
      positive_signals: [...new Set(positiveSignals)],
      negative_signals: [...new Set(negativeSignals)],
    },
    checks_performed: checksPerformed,
    latency_ms: Date.now() - t0,
    created_at: new Date().toISOString(),
  };
}
HEREDOC

cat > src/middleware/error.middleware.ts << 'HEREDOC'
import { Request, Response, NextFunction } from 'express';
import { logger } from '../utils/logger';
export function errorHandler(err: Error, req: Request, res: Response, _next: NextFunction): void {
  logger.error({ err, path: req.path }, 'Unhandled error');
  res.status(500).json({ error: { code: 'INTERNAL_ERROR', message: 'An unexpected error occurred' } });
}
export function notFound(req: Request, res: Response): void { res.status(404).json({ error: { code: 'NOT_FOUND', message: `Route ${req.method} ${req.path} not found` } }); }
HEREDOC

cat > src/middleware/ratelimit.middleware.ts << 'HEREDOC'
import rateLimit from 'express-rate-limit';
import { config } from '../utils/config';
export const rateLimiter = rateLimit({
  windowMs: config.rateLimit.windowMs, max: config.rateLimit.maxFree,
  standardHeaders: 'draft-7', legacyHeaders: false,
  keyGenerator: (req) => req.headers['authorization']?.replace('Bearer ', '') ?? req.ip ?? 'unknown',
  handler: (_req, res) => { res.status(429).json({ error: { code: 'RATE_LIMIT_EXCEEDED', message: 'Too many requests.' } }); },
});
HEREDOC

cat > src/routes/health.route.ts << 'HEREDOC'
import { Router, Request, Response } from 'express';
export const healthRouter = Router();
const startTime = Date.now();
healthRouter.get('/', (_req: Request, res: Response) => {
  res.status(200).json({ status: 'ok', version: '1.0.0', uptime_seconds: Math.floor((Date.now() - startTime) / 1000), timestamp: new Date().toISOString() });
});
HEREDOC

cat > src/routes/score.route.ts << 'HEREDOC'
import { Router, Request, Response, NextFunction } from 'express';
import { scoreSchema, batchSchema } from '../utils/validation';
import { scoreLead } from '../services/leadquality.service';
import type { ScoreRequest, BatchRequest } from '../types/index';
export const scoreRouter = Router();

scoreRouter.post('/', async (req: Request, res: Response, next: NextFunction) => {
  try {
    const { error, value } = scoreSchema.validate(req.body, { abortEarly: false });
    if (error) { res.status(422).json({ error: { code: 'VALIDATION_ERROR', message: 'Validation failed', details: error.details.map((d) => d.message) } }); return; }
    const result = await scoreLead(value as ScoreRequest);
    res.status(200).json(result);
  } catch (err) { next(err); }
});

scoreRouter.post('/batch', async (req: Request, res: Response, next: NextFunction) => {
  try {
    const { error, value } = batchSchema.validate(req.body, { abortEarly: false });
    if (error) { res.status(422).json({ error: { code: 'VALIDATION_ERROR', message: 'Validation failed', details: error.details.map((d) => d.message) } }); return; }
    const t0 = Date.now();
    const results = await Promise.allSettled((value as BatchRequest).leads.map((l: ScoreRequest) => scoreLead(l)));
    const out = results.map((r) => r.status === 'fulfilled' ? r.value : { error: r.reason instanceof Error ? r.reason.message : 'Unknown' });
    res.status(200).json({ batch_id: `batch_${Date.now()}`, total: (value as BatchRequest).leads.length, results: out, latency_ms: Date.now() - t0 });
  } catch (err) { next(err); }
});
HEREDOC

cat > src/routes/openapi.route.ts << 'HEREDOC'
import { Router, Request, Response } from 'express';
import { config } from '../utils/config';
export const openapiRouter = Router();
export const docsRouter = Router();

const docsHtml = `<!DOCTYPE html>
<html>
<head>
  <title>Lead Quality API — Docs</title>
  <meta charset="utf-8"/>
  <meta name="viewport" content="width=device-width, initial-scale=1">
  <style>
    body { font-family: system-ui, sans-serif; max-width: 800px; margin: 0 auto; padding: 2rem; color: #333; }
    h1 { font-size: 1.8rem; margin-bottom: 0.25rem; }
    h2 { font-size: 1.2rem; margin-top: 2rem; border-bottom: 1px solid #eee; padding-bottom: 0.5rem; }
    .badge { display: inline-block; padding: 2px 8px; border-radius: 4px; font-size: 12px; font-weight: bold; margin-right: 8px; }
    .post { background: #e8f5e9; color: #2e7d32; }
    .get { background: #e3f2fd; color: #1565c0; }
    .endpoint { background: #f5f5f5; padding: 1rem; border-radius: 8px; margin-bottom: 1rem; }
    .path { font-family: monospace; font-size: 1rem; font-weight: bold; }
    .desc { color: #666; font-size: 0.9rem; margin-top: 0.25rem; }
    pre { background: #1e1e1e; color: #d4d4d4; padding: 1rem; border-radius: 6px; overflow-x: auto; font-size: 13px; }
    table { width: 100%; border-collapse: collapse; font-size: 14px; margin-top: 8px; }
    th, td { text-align: left; padding: 8px; border: 1px solid #ddd; }
    th { background: #f5f5f5; }
  </style>
</head>
<body>
  <h1>Lead Quality API</h1>
  <p>Score any lead's quality and conversion likelihood — B2B detection, company enrichment, contact validation and AI-powered scoring.</p>
  <p><strong>Base URL:</strong> <code>https://lead-quality-api.onrender.com</code></p>

  <h2>Quick start</h2>
  <pre>const res = await fetch("https://lead-quality-api.onrender.com/v1/score", {
  method: "POST",
  headers: { "Content-Type": "application/json" },
  body: JSON.stringify({
    email: "john@stripe.com",
    phone: "+14155552671",
    domain: "stripe.com"
  })
});
const { lead_score, quality, likely_to_convert, is_b2b } = await res.json();
if (quality === "excellent") prioritizeLead();
else if (likely_to_convert) addToNurture();
else deprioritize();</pre>

  <h2>Endpoints</h2>
  <div class="endpoint">
    <div><span class="badge post">POST</span><span class="path">/v1/score</span></div>
    <div class="desc">Score a single lead</div>
    <pre>curl -X POST https://lead-quality-api.onrender.com/v1/score \\
  -H "Content-Type: application/json" \\
  -d '{"email": "john@stripe.com", "domain": "stripe.com"}'</pre>
  </div>
  <div class="endpoint">
    <div><span class="badge post">POST</span><span class="path">/v1/score/batch</span></div>
    <div class="desc">Score up to 20 leads in one request</div>
    <pre>curl -X POST https://lead-quality-api.onrender.com/v1/score/batch \\
  -H "Content-Type: application/json" \\
  -d '{"leads": [{"email": "john@stripe.com"}, {"email": "test@gmail.com"}]}'</pre>
  </div>

  <h2>Example Response</h2>
  <pre>{
  "id": "lead_abc123",
  "lead_score": 82,
  "quality": "excellent",
  "is_b2b": true,
  "likely_to_convert": true,
  "conversion_confidence": 0.82,
  "contact": {
    "email_valid": true,
    "email_disposable": false,
    "email_free_provider": false,
    "phone_valid": true,
    "phone_line_type": "mobile"
  },
  "company": {
    "name": "Stripe",
    "industry": "Financial Technology",
    "company_size": "enterprise",
    "is_b2b": true,
    "technologies": ["Payments", "APIs"]
  },
  "conversion_signals": {
    "positive_signals": ["Business email", "Enterprise company", "B2B product"],
    "negative_signals": []
  },
  "latency_ms": 1240
}</pre>

  <h2>Quality levels</h2>
  <table>
    <tr><th>Quality</th><th>Score range</th><th>Meaning</th></tr>
    <tr><td>excellent</td><td>80–100</td><td>High priority lead — contact immediately</td></tr>
    <tr><td>good</td><td>60–79</td><td>Worth pursuing — add to active pipeline</td></tr>
    <tr><td>fair</td><td>40–59</td><td>Moderate quality — add to nurture sequence</td></tr>
    <tr><td>poor</td><td>0–39</td><td>Low quality — deprioritize or discard</td></tr>
  </table>

  <h2>OpenAPI Spec</h2>
  <p><a href="/openapi.json">Download openapi.json</a></p>
</body>
</html>`;

docsRouter.get('/', (_req: Request, res: Response) => {
  res.setHeader('Content-Type', 'text/html');
  res.send(docsHtml);
});

openapiRouter.get('/', (_req: Request, res: Response) => {
  res.status(200).json({
    openapi: '3.0.3',
    info: { title: 'Lead Quality API', version: '1.0.0', description: 'Score lead quality — B2B detection, company enrichment and conversion likelihood.' },
    servers: [{ url: 'https://lead-quality-api.onrender.com', description: 'Production' }, { url: `http://localhost:${config.server.port}`, description: 'Local' }],
    paths: {
      '/v1/health': { get: { summary: 'Health check', operationId: 'getHealth', responses: { '200': { description: 'Service is healthy' } } } },
      '/v1/score': {
        post: { summary: 'Score a single lead', operationId: 'scoreLead', requestBody: { required: true, content: { 'application/json': { schema: { $ref: '#/components/schemas/ScoreRequest' }, examples: { full: { summary: 'Full scoring', value: { email: 'john@stripe.com', phone: '+14155552671', domain: 'stripe.com' } }, email_only: { summary: 'Email only', value: { email: 'john@stripe.com' } } } } } }, responses: { '200': { description: 'Lead quality score' }, '422': { description: 'Validation error' } } },
      },
      '/v1/score/batch': { post: { summary: 'Score up to 20 leads', operationId: 'scoreBatch', requestBody: { required: true, content: { 'application/json': { schema: { $ref: '#/components/schemas/BatchRequest' } } } }, responses: { '200': { description: 'Batch results' } } } },
    },
    components: {
      schemas: {
        ScoreRequest: { type: 'object', properties: { email: { type: 'string', example: 'john@stripe.com' }, phone: { type: 'string', example: '+14155552671' }, domain: { type: 'string', example: 'stripe.com' }, company_name: { type: 'string', example: 'Stripe' } }, minProperties: 1 },
        BatchRequest: { type: 'object', required: ['leads'], properties: { leads: { type: 'array', items: { $ref: '#/components/schemas/ScoreRequest' }, minItems: 1, maxItems: 20 } } },
      },
    },
  });
});
HEREDOC

cat > src/app.ts << 'HEREDOC'
import express from 'express';
import cors from 'cors';
import helmet from 'helmet';
import compression from 'compression';
import pinoHttp from 'pino-http';
import { scoreRouter } from './routes/score.route';
import { healthRouter } from './routes/health.route';
import { openapiRouter, docsRouter } from './routes/openapi.route';
import { errorHandler, notFound } from './middleware/error.middleware';
import { rateLimiter } from './middleware/ratelimit.middleware';
import { logger } from './utils/logger';
import { config } from './utils/config';
const app = express();
app.use(helmet()); app.use(cors()); app.use(compression());
app.use(pinoHttp({ logger }));
app.use(express.json({ limit: '10mb' }));
app.use(express.urlencoded({ extended: true, limit: '10mb' }));
app.use(`/${config.server.apiVersion}/score`, rateLimiter);
app.use(`/${config.server.apiVersion}/score`, scoreRouter);
app.use(`/${config.server.apiVersion}/health`, healthRouter);
app.use('/openapi.json', openapiRouter);
app.use('/docs', docsRouter);
app.get('/', (_req, res) => res.redirect(`/${config.server.apiVersion}/health`));
app.use(notFound);
app.use(errorHandler);
export { app };
HEREDOC

cat > src/index.ts << 'HEREDOC'
import { app } from './app';
import { config } from './utils/config';
import { logger } from './utils/logger';
const server = app.listen(config.server.port, () => { logger.info({ port: config.server.port, env: config.server.nodeEnv }, '🚀 Lead Quality API started'); });
const shutdown = (signal: string) => { logger.info({ signal }, 'Shutting down'); server.close(() => { logger.info('Closed'); process.exit(0); }); setTimeout(() => process.exit(1), 10_000); };
process.on('SIGTERM', () => shutdown('SIGTERM'));
process.on('SIGINT', () => shutdown('SIGINT'));
process.on('unhandledRejection', (reason) => logger.error({ reason }, 'Unhandled rejection'));
process.on('uncaughtException', (err) => { logger.fatal({ err }, 'Uncaught exception'); process.exit(1); });
HEREDOC

cat > jest.config.js << 'HEREDOC'
module.exports = { preset: 'ts-jest', testEnvironment: 'node', rootDir: '.', testMatch: ['**/tests/**/*.test.ts'], collectCoverageFrom: ['src/**/*.ts', '!src/index.ts'], setupFiles: ['<rootDir>/tests/setup.ts'] };
HEREDOC

cat > tests/setup.ts << 'HEREDOC'
process.env.ANTHROPIC_API_KEY = 'sk-ant-test-key';
process.env.NODE_ENV = 'test';
process.env.LOG_LEVEL = 'silent';
HEREDOC

cat > .gitignore << 'HEREDOC'
node_modules/
dist/
.env
coverage/
*.log
.DS_Store
HEREDOC

cat > render.yaml << 'HEREDOC'
services:
  - type: web
    name: lead-quality-api
    runtime: node
    buildCommand: npm install && npm run build
    startCommand: node dist/index.js
    healthCheckPath: /v1/health
    envVars:
      - key: NODE_ENV
        value: production
      - key: LOG_LEVEL
        value: info
      - key: ANTHROPIC_API_KEY
        sync: false
HEREDOC

echo ""
echo "✅ All files created! Run: npm install"