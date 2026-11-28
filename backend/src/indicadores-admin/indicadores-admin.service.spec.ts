/// <reference types="jest" />
import { BadRequestException } from '@nestjs/common';
import type { PrismaService } from '../prisma/prisma.service';
import { IndicadoresAdminService } from './indicadores-admin.service';

// A validação do período acontece antes de qualquer consulta ao banco
describe('IndicadoresAdminService (validação do período, HU56)', () => {
  const service = new IndicadoresAdminService({} as unknown as PrismaService);

  it('recusa só a data inicial', async () => {
    await expect(service.obter({ inicio: '2026-11-01' })).rejects.toBeInstanceOf(
      BadRequestException,
    );
  });

  it('recusa só a data final', async () => {
    await expect(service.obter({ fim: '2026-11-30' })).rejects.toBeInstanceOf(
      BadRequestException,
    );
  });

  it('recusa data inicial posterior à final', async () => {
    await expect(
      service.obter({ inicio: '2026-11-30', fim: '2026-11-01' }),
    ).rejects.toBeInstanceOf(BadRequestException);
  });

  it('recusa período maior que 366 dias', async () => {
    await expect(
      service.obter({ inicio: '2025-01-01', fim: '2026-12-31' }),
    ).rejects.toBeInstanceOf(BadRequestException);
  });

  it('recusa data que não existe', async () => {
    await expect(
      service.obter({ inicio: '2026-02-30', fim: '2026-03-10' }),
    ).rejects.toBeInstanceOf(BadRequestException);
  });
});