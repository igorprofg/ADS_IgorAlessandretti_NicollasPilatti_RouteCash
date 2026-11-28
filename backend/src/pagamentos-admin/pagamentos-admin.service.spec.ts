/// <reference types="jest" />
import {
  BadRequestException,
  ConflictException,
  NotFoundException,
} from '@nestjs/common';
import type { PrismaService } from '../prisma/prisma.service';
import { PagamentosAdminService } from './pagamentos-admin.service';

function pagamento(parcial: Record<string, unknown> = {}) {
  return {
    id_pagamento: 'p1',
    id_assinatura: 'a1',
    valor: 19.9,
    data_vencimento: new Date('2026-12-01T00:00:00.000Z'),
    data_pagamento: null,
    situacao: 'PENDENTE',
    asaas_payment_id: null,
    data_cadastro: new Date('2026-11-20T10:00:00.000Z'),
    data_atualizacao: new Date('2026-11-20T10:00:00.000Z'),
    assinatura: {
      situacao: 'ATIVA',
      usuario: { id_usuario: 'u1', nome: 'Ana', email: 'ana@teste.com' },
      plano: { nome: 'Plano Mensal' },
    },
    ...parcial,
  };
}

describe('PagamentosAdminService (regras do RF18)', () => {
  const prisma = {
    assinatura: { findUnique: jest.fn() },
    pagamento: {
      findUnique: jest.fn(),
      findFirst: jest.fn(),
      create: jest.fn(),
      update: jest.fn(),
      findMany: jest.fn(),
      count: jest.fn(),
    },
  };
  const service = new PagamentosAdminService(prisma as unknown as PrismaService);

  const dadosBase = { id_assinatura: 'a1', valor: 19.9, data_vencimento: '2026-12-01' };

  beforeEach(() => {
    jest.resetAllMocks();
    prisma.assinatura.findUnique.mockResolvedValue({ id_assinatura: 'a1', origem: 'MANUAL' });
    prisma.pagamento.findFirst.mockResolvedValue(null);
    prisma.pagamento.create.mockResolvedValue(pagamento());
  });

  describe('registrar', () => {
    it('cria pendente, sem data de pagamento, por padrão', async () => {
      await service.registrar(dadosBase);

      expect(prisma.pagamento.create).toHaveBeenCalledWith(
        expect.objectContaining({
          data: expect.objectContaining({ situacao: 'PENDENTE', data_pagamento: null }),
        }),
      );
    });

    it('usa a data de hoje quando é pago e a data não vem', async () => {
      await service.registrar({ ...dadosBase, situacao: 'PAGO' as never });

      expect(prisma.pagamento.create).toHaveBeenCalledWith(
        expect.objectContaining({
          data: expect.objectContaining({ situacao: 'PAGO', data_pagamento: expect.any(Date) }),
        }),
      );
    });

    it('recusa assinatura inexistente (404)', async () => {
      prisma.assinatura.findUnique.mockResolvedValue(null);
      await expect(service.registrar(dadosBase)).rejects.toBeInstanceOf(NotFoundException);
    });

    it('recusa pagamento manual em assinatura do Asaas (409)', async () => {
      prisma.assinatura.findUnique.mockResolvedValue({ id_assinatura: 'a1', origem: 'ASAAS' });
      await expect(service.registrar(dadosBase)).rejects.toBeInstanceOf(ConflictException);
    });

    it('recusa data inexistente', async () => {
      await expect(
        service.registrar({ ...dadosBase, data_vencimento: '2026-02-30' }),
      ).rejects.toBeInstanceOf(BadRequestException);
    });

    it('recusa data de pagamento em pagamento que não é pago', async () => {
      await expect(
        service.registrar({ ...dadosBase, data_pagamento: '2026-11-20' }),
      ).rejects.toBeInstanceOf(BadRequestException);
    });

    it('recusa data de pagamento no futuro', async () => {
      await expect(
        service.registrar({ ...dadosBase, situacao: 'PAGO' as never, data_pagamento: '2999-01-01' }),
      ).rejects.toBeInstanceOf(BadRequestException);
    });

    it('recusa o mesmo vencimento da mesma assinatura (409)', async () => {
      prisma.pagamento.findFirst.mockResolvedValue(pagamento());
      await expect(service.registrar(dadosBase)).rejects.toBeInstanceOf(ConflictException);
      expect(prisma.pagamento.create).not.toHaveBeenCalled();
    });
  });

  describe('atualizarSituacao', () => {
    it('bloqueia pagamento gerenciado pelo Asaas (409)', async () => {
      prisma.pagamento.findUnique.mockResolvedValue(pagamento({ asaas_payment_id: 'pay_1' }));
      await expect(
        service.atualizarSituacao('p1', { situacao: 'PAGO' as never }),
      ).rejects.toBeInstanceOf(ConflictException);
      expect(prisma.pagamento.update).not.toHaveBeenCalled();
    });

    it('recusa repetir a mesma situação', async () => {
      prisma.pagamento.findUnique.mockResolvedValue(pagamento());
      await expect(
        service.atualizarSituacao('p1', { situacao: 'PENDENTE' as never }),
      ).rejects.toBeInstanceOf(BadRequestException);
    });

    it('marca como pago e grava a data', async () => {
      prisma.pagamento.findUnique.mockResolvedValue(pagamento());
      prisma.pagamento.update.mockResolvedValue(pagamento({ situacao: 'PAGO' }));

      await service.atualizarSituacao('p1', { situacao: 'PAGO' as never });

      expect(prisma.pagamento.update).toHaveBeenCalledWith(
        expect.objectContaining({
          data: { situacao: 'PAGO', data_pagamento: expect.any(Date) },
        }),
      );
    });

    it('ao sair de pago, limpa a data de pagamento', async () => {
      prisma.pagamento.findUnique.mockResolvedValue(
        pagamento({ situacao: 'PAGO', data_pagamento: new Date('2026-11-20T00:00:00.000Z') }),
      );
      prisma.pagamento.update.mockResolvedValue(pagamento({ situacao: 'VENCIDO' }));

      await service.atualizarSituacao('p1', { situacao: 'VENCIDO' as never });

      expect(prisma.pagamento.update).toHaveBeenCalledWith(
        expect.objectContaining({ data: { situacao: 'VENCIDO', data_pagamento: null } }),
      );
    });
  });

  it('marca em_atraso só para pendente com vencimento passado', async () => {
    prisma.pagamento.findUnique.mockResolvedValue(
      pagamento({ data_vencimento: new Date('2020-01-01T00:00:00.000Z') }),
    );
    const atrasado = await service.buscarUm('p1');
    expect(atrasado.em_atraso).toBe(true);

    prisma.pagamento.findUnique.mockResolvedValue(
      pagamento({ situacao: 'VENCIDO', data_vencimento: new Date('2020-01-01T00:00:00.000Z') }),
    );
    const vencido = await service.buscarUm('p1');
    expect(vencido.em_atraso).toBe(false);
  });
});