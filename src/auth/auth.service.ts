import { Injectable, UnauthorizedException } from '@nestjs/common';
import { JwtService } from '@nestjs/jwt';
import * as bcrypt from 'bcrypt';
import { PrismaService } from '../prisma/prisma.service';

@Injectable()
export class AuthService {
  constructor(
    private readonly jwt: JwtService,
    private readonly prisma: PrismaService,
  ) {}

  async login(username: string, password: string): Promise<{ accessToken: string }> {
    const admin = await this.prisma.admin.findUnique({ where: { username } });
    const passwordMatches = admin ? await bcrypt.compare(password, admin.passwordHash) : false;

    if (!admin || !passwordMatches) {
      throw new UnauthorizedException('Invalid credentials');
    }

    const accessToken = await this.jwt.signAsync({ sub: admin.id, username: admin.username, role: 'admin' });
    return { accessToken };
  }
}
