import { Module } from '@nestjs/common';
import { UsersModule } from '../users/users.module';
import { WalletModule } from '../wallet/wallet.module';
import { TelegramService } from './telegram.service';

@Module({
  imports: [UsersModule, WalletModule],
  providers: [TelegramService],
})
export class TelegramModule {}
