/// <reference types="jest" />
import { cnpjValido, cpfValido, documentoValido } from './validar-documento';

describe('cpfValido', () => {
  it('aceita um CPF válido', () => {
    expect(cpfValido('52998224725')).toBe(true);
  });

  it('recusa dígito verificador errado', () => {
    expect(cpfValido('52998224724')).toBe(false);
  });

  it('recusa sequência repetida e tamanho errado', () => {
    expect(cpfValido('11111111111')).toBe(false);
    expect(cpfValido('123')).toBe(false);
  });
});

describe('cnpjValido', () => {
  it('aceita um CNPJ válido', () => {
    expect(cnpjValido('11222333000181')).toBe(true);
  });

  it('recusa dígito verificador errado', () => {
    expect(cnpjValido('11222333000180')).toBe(false);
  });

  it('recusa sequência repetida', () => {
    expect(cnpjValido('00000000000000')).toBe(false);
  });
});

describe('documentoValido', () => {
  it('escolhe CPF com 11 dígitos e CNPJ com 14', () => {
    expect(documentoValido('52998224725')).toBe(true);
    expect(documentoValido('11222333000181')).toBe(true);
    expect(documentoValido('5299822472')).toBe(false);
  });
});