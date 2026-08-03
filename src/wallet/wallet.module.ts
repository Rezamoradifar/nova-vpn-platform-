import { Module } from '@nestjs/common';
import { AuthModule } from '../auth/auth.module';
import { ZarinpalModule } from '../payments/zarinpal/zarinpal.module';
import { WalletController } from './wallet.controller';
import { WalletService } from './wallet.service';

@Module({
  imports: [ZarinpalModule, AuthModule],
  controllers: [WalletController],
  providers: [WalletService],
  exports: [WalletService],
})
export class WalletModule {}
