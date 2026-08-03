import { UnauthorizedException } from '@nestjs/common';
import * as bcrypt from 'bcrypt';
import { AuthService } from './auth.service';

function createDeps() {
  const jwt = { signAsync: jest.fn().mockResolvedValue('signed-jwt-token') };
  const prisma = { admin: { findUnique: jest.fn() } };
  // eslint-disable-next-line @typescript-eslint/no-explicit-any
  const service = new AuthService(jwt as any, prisma as any);
  return { service, jwt, prisma };
}

describe('AuthService', () => {
  it('issues a JWT for correct credentials', async () => {
    const { service, prisma, jwt } = createDeps();
    const passwordHash = await bcrypt.hash('correct-password', 4);
    prisma.admin.findUnique.mockResolvedValue({ id: 'a1', username: 'admin', passwordHash });

    const result = await service.login('admin', 'correct-password');

    expect(result).toEqual({ accessToken: 'signed-jwt-token' });
    expect(jwt.signAsync).toHaveBeenCalledWith({ sub: 'a1', username: 'admin', role: 'admin' });
  });

  it('rejects an unknown username', async () => {
    const { service, prisma } = createDeps();
    prisma.admin.findUnique.mockResolvedValue(null);

    await expect(service.login('nobody', 'whatever123')).rejects.toBeInstanceOf(UnauthorizedException);
  });

  it('rejects an incorrect password', async () => {
    const { service, prisma } = createDeps();
    const passwordHash = await bcrypt.hash('correct-password', 4);
    prisma.admin.findUnique.mockResolvedValue({ id: 'a1', username: 'admin', passwordHash });

    await expect(service.login('admin', 'wrong-password')).rejects.toBeInstanceOf(UnauthorizedException);
  });
});
