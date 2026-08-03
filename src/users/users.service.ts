import { Injectable } from '@nestjs/common';
import type { User } from '@prisma/client';
import { PrismaService } from '../prisma/prisma.service';

@Injectable()
export class UsersService {
  constructor(private readonly prisma: PrismaService) {}

  async findOrCreateByTelegramId(telegramId: number, username?: string, firstName?: string): Promise<User> {
    const existing = await this.prisma.user.findUnique({ where: { telegramId: BigInt(telegramId) } });
    if (existing) {
      return existing;
    }

    return this.prisma.user.create({
      data: { telegramId: BigInt(telegramId), username, firstName },
    });
  }
}
