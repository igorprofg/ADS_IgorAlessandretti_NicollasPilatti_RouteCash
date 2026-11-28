/// <reference types="jest" />
import {
  BadRequestException,
  ConflictException,
  NotFoundException,
} from '@nestjs/common';
import type { PrismaService } from '../prisma/prisma.service';
import { AssinaturasAdminService } from './assinaturas-admin.service';

function assinatura(parcial: Record<string, unknown> = {}) {
  return {
    id_assinatura: 'a1',
    id_usuario: 'u1',
    id_plano: 'p1',
    situacao: 'ATIVA',
    origem: 'MANUAL',
    data_inicio: new Date('2026-11-01T00:00:00.000Z'),
    data_vencimento: new Date('2099-12-01T00:00:00.000Z'),
    data_cancelamento: null,
    data_cadastro: new Date('2026-11-01T10:00:00.000Z'),
    data_atualizacao: new Date('2026-11-01T10:00:00.000Z'),
    asaas_checkout_id: null,
    asaas_subscription_id: null,
    usuario: { id_usuario: 'u1', nome: 'Ana', email: 'ana@teste.com', status_conta: 'ATIVO' },
    plano: { id_plano: 'p1', nome: 'Plano Mensal', valor: 19.9, periodo_cobranca: 'MENSAL' },
    ...parcial,
  };
}

describe('AssinaturasAdminService (regras do RF17)', () => {
  const prisma = {
    assinatura: {
      findUnique: jest.fn(),
      findFirst: jest.fn(),
      update: jest.fn(),
      findMany: jest.fn(),
      count: jest.fn(),
    },
  };
  const service = new AssinaturasAdminService(prisma as unknown as PrismaService);

  beforeEach(() => {
    jest.resetAllMocks();
  });

  it('retorna 404 quando a assinatura não existe', async () => {
    prisma.assinatura.findUnique.mockResolvedValue(null);
    await expect(service.suspender('a1')).rejects.toBeInstanceOf(NotFoundException);
  });

  describe('suspender', () => {
    it('suspende uma assinatura ativa', async () => {
      prisma.assinatura.findUnique.mockResolvedValue(assinatura());
      prisma.assinatura.update.mockResolvedValue(assinatura({ situacao: 'SUSPENSA' }));

      const resultado = await service.suspender('a1');

      expect(resultado.situacao).toBe('SUSPENSA');
      expect(prisma.assinatura.update).toHaveBeenCalledWith(
        expect.objectContaining({
          where: { id_assinatura: 'a1' },
          data: { situacao: 'SUSPENSA' },
        }),
      );
    });

    it('recusa quando não está ativa', async () => {
      prisma.assinatura.findUnique.mockResolvedValue(assinatura({ situacao: 'PENDENTE' }));
      await expect(service.suspender('a1')).rejects.toBeInstanceOf(BadRequestException);
      expect(prisma.assinatura.update).not.toHaveBeenCalled();
    });
  });

  describe('reativar', () => {
    it('reativa uma assinatura suspensa', async () => {
      prisma.assinatura.findUnique.mockResolvedValue(assinatura({ situacao: 'SUSPENSA' }));
      prisma.assinatura.findFirst.mockResolvedValue(null);
      prisma.assinatura.update.mockResolvedValue(assinatura({ situacao: 'ATIVA' }));

      const resultado = await service.reativar('a1');

      expect(resultado.situacao).toBe('ATIVA');
    });

    it('recusa quando não está suspensa', async () => {
      prisma.assinatura.findUnique.mockResolvedValue(assinatura({ situacao: 'ATIVA' }));
      await expect(service.reativar('a1')).rejects.toBeInstanceOf(BadRequestException);
    });

    it('recusa (409) se o usuário tem outra assinatura em aberto', async () => {
      prisma.assinatura.findUnique.mockResolvedValue(assinatura({ situacao: 'SUSPENSA' }));
      prisma.assinatura.findFirst.mockResolvedValue(assinatura({ id_assinatura: 'a2' }));
      await expect(service.reativar('a1')).rejects.toBeInstanceOf(ConflictException);
      expect(prisma.assinatura.update).not.toHaveBeenCalled();
    });
  });

  describe('cancelar', () => {
    it('cancela e grava a data do cancelamento', async () => {
      prisma.assinatura.findUnique.mockResolvedValue(assinatura());
      prisma.assinatura.update.mockResolvedValue(assinatura({ situacao: 'CANCELADA' }));

      await service.cancelar('a1');

      expect(prisma.assinatura.update).toHaveBeenCalledWith(
        expect.objectContaining({
          data: expect.objectContaining({
            situacao: 'CANCELADA',
            data_cancelamento: expect.any(Date),
          }),
        }),
      );
    });

    it('recusa cancelar duas vezes', async () => {
      prisma.assinatura.findUnique.mockResolvedValue(assinatura({ situacao: 'CANCELADA' }));
      await expect(service.cancelar('a1')).rejects.toBeInstanceOf(BadRequestException);
    });
  });

  describe('ativar (assinatura manual pendente)', () => {
    it('ativa com início hoje e vencimento pelo período do plano', async () => {
      prisma.assinatura.findUnique.mockResolvedValue(
        assinatura({ situacao: 'PENDENTE', data_inicio: null, data_vencimento: null }),
      );
      prisma.assinatura.update.mockResolvedValue(assinatura());

      await service.ativar('a1');

      expect(prisma.assinatura.update).toHaveBeenCalledWith(
        expect.objectContaining({
          data: expect.objectContaining({
            situacao: 'ATIVA',
            data_inicio: expect.any(Date),
            data_vencimento: expect.any(Date),
          }),
        }),
      );
    });

    it('recusa assinatura do Asaas (quem ativa é o Webhook)', async () => {
      prisma.assinatura.findUnique.mockResolvedValue(
        assinatura({ situacao: 'PENDENTE', origem: 'ASAAS' }),
      );
      await expect(service.ativar('a1')).rejects.toBeInstanceOf(ConflictException);
    });

    it('recusa quando não está pendente', async () => {
      prisma.assinatura.findUnique.mockResolvedValue(assinatura({ situacao: 'ATIVA' }));
      await expect(service.ativar('a1')).rejects.toBeInstanceOf(BadRequestException);
    });
  });
});