/// <reference types="jest" />
import { adicionarMeses, mesesDoPeriodo } from './periodo-cobranca';

const data = (texto: string) => new Date(`${texto}T00:00:00.000Z`);
const texto = (d: Date) => d.toISOString().slice(0, 10);

describe('mesesDoPeriodo', () => {
  it('converte os períodos padrão em meses', () => {
    expect(mesesDoPeriodo('MENSAL')).toBe(1);
    expect(mesesDoPeriodo('TRIMESTRAL')).toBe(3);
    expect(mesesDoPeriodo('SEMESTRAL')).toBe(6);
    expect(mesesDoPeriodo('ANUAL')).toBe(12);
  });

  it('aceita minúsculas e espaços', () => {
    expect(mesesDoPeriodo(' mensal ')).toBe(1);
  });

  it('devolve null para período desconhecido', () => {
    expect(mesesDoPeriodo('QUINZENAL')).toBeNull();
    expect(mesesDoPeriodo('')).toBeNull();
  });
});

describe('adicionarMeses', () => {
  it('soma meses simples', () => {
    expect(texto(adicionarMeses(data('2026-11-15'), 1))).toBe('2026-12-15');
  });

  it('31/01 + 1 mês = 28/02 (ano comum)', () => {
    expect(texto(adicionarMeses(data('2026-01-31'), 1))).toBe('2026-02-28');
  });

  it('31/01 + 1 mês = 29/02 (ano bissexto)', () => {
    expect(texto(adicionarMeses(data('2028-01-31'), 1))).toBe('2028-02-29');
  });

  it('31/10 + 1 mês = 30/11', () => {
    expect(texto(adicionarMeses(data('2026-10-31'), 1))).toBe('2026-11-30');
  });

  it('vira o ano', () => {
    expect(texto(adicionarMeses(data('2026-12-19'), 1))).toBe('2027-01-19');
  });

  it('plano anual soma 12 meses', () => {
    expect(texto(adicionarMeses(data('2026-11-24'), 12))).toBe('2027-11-24');
  });
});